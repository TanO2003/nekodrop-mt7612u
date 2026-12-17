// SPDX-License-Identifier: GPL-2.0-only
/*
 * nekodrop-radio-mt76x2u: user-mode MediaTek MT7612U (MT76x2 USB) radio daemon
 * for nekodrop.
 *
 * It owns the MT7612U through libusb / WinUSB (OpenIPC devourer's mt7612u
 * backend) and speaks nekodrop's radio link v3 over the named pipe
 * \\.\pipe\winawdl-radio, exactly like the Intel (iwxradio), Realtek
 * (devourer/rtw89) and MediaTek-PCIe (mtradio/mtkradio) radios. nekodrop's own
 * awdld connects to it; there is no TCP bridge.
 *
 * Provenance: the chip bring-up, RX loop, TX, hardware-ACK and per-frame rate
 * handling are ported unchanged from the proven DropBridge MT7612U backend
 * (src/radio_usb/main.cpp, which received a real iPhone AirDrop on this
 * hardware). The one substantive change is the transport: DropBridge served
 * radio link v3 over a localhost TCP socket (Dart has no named-pipe API);
 * nekodrop's awdld opens the named pipe, so this daemon serves the identical
 * framing over PipeServer (pipe_link.h). It never touches PCIe, the register
 * proxy, or the AX200.
 *
 * Modes:
 *   --probe   enumerate + open the USB device only (no claim/reset/init/TX)
 *   --check   print the build profile, access no hardware
 *   <channel> [width_mhz]    serve awdld on \\.\pipe\winawdl-radio
 *
 * Fixed MT7612U profile: USB 0e8d:7612 only, 20 MHz, channel 6 / 44 / 149,
 * per-frame OFDM 6 Mbps default rate (overridable by the client's radiotap).
 */
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <array>
#include <atomic>
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <thread>
#include <vector>

#include <libusb.h>

#include "DeviceConfig.h"
#include "IRadio.h"
#include "RxPacket.h"
#include "SelectedChannel.h"
#include "UsbOpen.h"
#include "WiFiDriver.h"
#include "logger.h"

#include "bssid_filter.h"
#include "mt7612u_profile.h"
#include "peer_telemetry.h"
#include "pipe_link.h"
#include "radio_link.h"

namespace {

constexpr int kRssiFloorDbm = -110;
constexpr size_t kRadiotapBytes = 10;
constexpr uint32_t kRadiotapPresent = (1u << 1) | (1u << 5); /* Flags + dBm signal */

int env_int(const char *name, int fallback) {
  const char *v = std::getenv(name);
  return v ? std::atoi(v) : fallback;
}

bool env_flag(const char *name) {
  const char *v = std::getenv(name);
  return v && *v && std::strcmp(v, "0") != 0;
}

uint16_t env_hex16(const char *name, uint16_t fallback) {
  const char *v = std::getenv(name);
  return v ? static_cast<uint16_t>(std::strtoul(v, nullptr, 0)) : fallback;
}

std::atomic<bool> g_stop{false};
bool stopping() { return g_stop.load(); }

BOOL WINAPI on_console(DWORD) {
  g_stop = true;
  return TRUE;
}

ChannelWidth_t width_from_mhz(int mhz) {
  switch (mhz) {
    case 40: return CHANNEL_WIDTH_40;
    case 80: return CHANNEL_WIDTH_80;
    default: return CHANNEL_WIDTH_20;
  }
}

/* 80 MHz primary-channel offset inside the wide channel; 20/40 keep 0. */
uint8_t channel_offset_for(uint8_t channel, int width_mhz) {
  if (width_mhz != 80) return 0;
  static const uint8_t blocks[] = {36, 52, 100, 116, 132, 149};
  for (uint8_t block : blocks) {
    if (channel >= block && channel < block + 16) {
      const int pos = channel - block;
      if (pos < 4) return 1;
      if (pos < 8) return 2;
      if (pos < 12) return 3;
      return 4;
    }
  }
  return 0;
}

// Diagnostics, ported from DropBridge's telemetry counters.
std::atomic<uint64_t> g_rx_cb{0};
std::atomic<uint64_t> g_rx_crc{0};
std::atomic<uint64_t> g_rx_small{0};
std::atomic<uint64_t> g_rx_filtered{0};
std::atomic<uint64_t> g_rx_sent{0};
PeerTelemetry g_peer;

struct FilterState {
  std::mutex mu;
  BssidFilter filter; // set by SET_BSSID_FILTER, read by on_rx
  std::array<uint8_t, 6> own{};
  bool has_own = false;
};

/* RX callback: filter, build radiotap, and push the framed RX message straight
 * to the named pipe. The pipe's send() batches nothing extra; at MT7612U rates
 * one WriteFile per frame is well within budget. */
void on_rx(const Packet &packet, PipeServer &pipe, FilterState &state,
           std::atomic<bool> &client_ready) {
  g_rx_cb.fetch_add(1);
  if (!client_ready.load(std::memory_order_relaxed)) return;
  if (packet.RxAtrib.pkt_rpt_type != RX_PACKET_TYPE::NORMAL_RX) return;
  if (packet.RxAtrib.crc_err) {
    g_rx_crc.fetch_add(1);
    return;
  }
  const std::span<uint8_t> frame = packet.Data;
  if (frame.size() < 24) {
    g_rx_small.fetch_add(1);
    return;
  }
  {
    std::lock_guard<std::mutex> lock(state.mu);
    if (!state.filter.passes(frame)) {
      g_rx_filtered.fetch_add(1);
      return;
    }
    if (state.has_own) g_peer.observe(packet, state.own);
  }

  std::vector<uint8_t> body(kRadiotapBytes + frame.size());
  body[2] = kRadiotapBytes;
  std::memcpy(&body[4], &kRadiotapPresent, sizeof(kRadiotapPresent));
  body[8] = packet.RxAtrib.fcs_present ? 0x10 : 0;
  const int dbm = kRssiFloorDbm + packet.RxAtrib.rssi[0];
  body[9] = static_cast<uint8_t>(static_cast<int8_t>(dbm));
  std::memcpy(body.data() + kRadiotapBytes, frame.data(), frame.size());
  if (body.size() > RADIO_LINK_MAX_PAYLOAD) {
    g_rx_small.fetch_add(1);
    return;
  }
  if (pipe.send(RADIO_LINK_RX, body)) g_rx_sent.fetch_add(1);
}

int probe_mt76x2u() {
  libusb_context *ctx = nullptr;
  if (libusb_init(&ctx) != 0) return 1;
  libusb_device **list = nullptr;
  const auto count = libusb_get_device_list(ctx, &list);
  int matches = 0, result = 2;
  for (std::ptrdiff_t i = 0; i < count; ++i) {
    libusb_device_descriptor d{};
    if (libusb_get_device_descriptor(list[i], &d) != 0 ||
        d.idVendor != mt7612u_profile::vid || d.idProduct != mt7612u_profile::pid)
      continue;
    ++matches;
    std::printf("USB %04x:%04x bus=%u address=%u\n", d.idVendor, d.idProduct,
                libusb_get_bus_number(list[i]), libusb_get_device_address(list[i]));
    libusb_device_handle *handle = nullptr;
    const int rc = libusb_open(list[i], &handle);
    std::printf("open=%s (%d); no initialization attempted\n", libusb_error_name(rc), rc);
    if (handle) libusb_close(handle);
    result = rc == 0 ? 0 : 3;
  }
  if (count >= 0) libusb_free_device_list(list, 1);
  libusb_exit(ctx);
  std::printf("matching USB devices=%d; PCIe adapters are never opened\n", matches);
  return matches == 1 ? result : 2;
}

int run(uint8_t channel, int width_mhz) {
  auto logger = std::make_shared<Logger>();
  const char *log_level = std::getenv("NEKO_MT76X2U_LOG_LEVEL");
  logger->set_level(log_level && std::strcmp(log_level, "warn") == 0
                        ? Logger::Level::Warn
                        : Logger::Level::Info);

  // Clean-stop handles, as in DropBridge: the service stops children without a
  // kill that would wedge the chip mid-USB-transfer. Open before the long
  // bring-up so a stop that lands during it is still honoured.
  HANDLE stop_event = OpenEventW(SYNCHRONIZE, FALSE, L"Local\\NekoMt76x2uRadioStop");
  HANDLE parent_process = nullptr;
  if (const char *parent_pid = std::getenv("NEKO_PARENT_PID")) {
    const DWORD pid = static_cast<DWORD>(std::strtoul(parent_pid, nullptr, 10));
    if (pid != 0) parent_process = OpenProcess(SYNCHRONIZE, FALSE, pid);
  }
  const auto stop_requested = [stop_event, parent_process] {
    if (g_stop.load()) return true;
    HANDLE handles[2];
    DWORD count = 0;
    if (stop_event) handles[count++] = stop_event;
    if (parent_process) handles[count++] = parent_process;
    return count != 0 &&
           WaitForMultipleObjects(count, handles, FALSE, 0) < WAIT_OBJECT_0 + count;
  };

  // Reserve the radio link before opening the USB adapter. A service or
  // test already using the shared link must keep exclusive ownership.
  const int rx_seconds = env_int("NEKO_MT76X2U_RX_ONLY_SECONDS", 0);
  PipeServer pipe(RADIO_LINK_PIPE_NAME, stop_requested);
  if (!pipe.valid()) {
    logger->error("radio: cannot reserve named pipe {}; no USB initialization attempted",
                  RADIO_LINK_PIPE_NAME);
    return 6;
  }

  libusb_context *ctx = nullptr;
  if (libusb_init(&ctx) != 0) {
    logger->error("radio: libusb_init failed");
    return 1;
  }

  const uint16_t vid = env_hex16("NEKO_MT76X2U_VID", mt7612u_profile::vid);
  const uint16_t pid = env_hex16("NEKO_MT76X2U_PID", mt7612u_profile::pid);
  if (vid != mt7612u_profile::vid || pid != mt7612u_profile::pid) {
    logger->error("this build refuses any target except USB 0e8d:7612");
    libusb_exit(ctx);
    return 2;
  }
  if (width_mhz != 20 || (channel != 6 && channel != 44 && channel != 149)) {
    logger->error("MT7612U profile requires 20 MHz and channel 6, 44 or 149");
    libusb_exit(ctx);
    return 2;
  }
  const char *firmware = std::getenv("DEVOURER_MT7612U_FW_DIR");
  if (!firmware || !*firmware ||
      !std::filesystem::is_regular_file(std::filesystem::path(firmware) / "mt7662.bin") ||
      !std::filesystem::is_regular_file(std::filesystem::path(firmware) / "mt7662_rom_patch.bin")) {
    logger->error("set DEVOURER_MT7612U_FW_DIR to a directory with both MediaTek firmware files");
    libusb_exit(ctx);
    return 4;
  }

  libusb_device **devices = nullptr;
  const auto device_count = libusb_get_device_list(ctx, &devices);
  int matching = 0;
  for (std::ptrdiff_t i = 0; i < device_count; ++i) {
    libusb_device_descriptor d{};
    if (libusb_get_device_descriptor(devices[i], &d) == 0 &&
        d.idVendor == vid && d.idProduct == pid)
      ++matching;
  }
  if (device_count >= 0) libusb_free_device_list(devices, 1);
  if (matching != 1) {
    logger->error("MT7612U requires exactly one USB 0e8d:7612; found {}", matching);
    libusb_exit(ctx);
    return 2;
  }

  libusb_device_handle *handle = libusb_open_device_with_vid_pid(ctx, vid, pid);
  if (!handle) {
    logger->error("radio: cannot open USB {:04x}:{:04x}; check its WinUSB binding", vid, pid);
    libusb_exit(ctx);
    return 2;
  }
  if (stop_requested()) {
    logger->warn("radio: stop requested before bring-up; exiting");
    libusb_close(handle);
    libusb_exit(ctx);
    return 0;
  }

  int iface = devourer::find_wifi_interface(handle);
  std::shared_ptr<devourer::UsbDeviceLock> usb_lock;
  const bool skip_reset = env_flag("NEKO_MT76X2U_SKIP_RESET");
  int rc;
  if (skip_reset) {
    rc = devourer::claim_interface_then_reset(handle, iface, logger, false, usb_lock);
  } else {
    rc = devourer::claim_interface_reset_reopen(ctx, handle, logger, true, usb_lock);
    iface = devourer::find_wifi_interface(handle);
  }
  if (rc != 0) {
    logger->error("radio: claim/reset failed: {}", rc);
    libusb_close(handle);
    libusb_exit(ctx);
    return 3;
  }


  WiFiDriver driver(logger);
  devourer::DeviceConfig config;
  config.rx.enable_with_tx = true;
  config.rx.keep_corrupted = true;
  int retry_limit = env_int("NEKO_MT76X2U_RETRY_LIMIT", 7);
  retry_limit = std::clamp(retry_limit, 0, 63);
  config.tx.retry_limit = retry_limit;
  config.tuning.fastretune_fw = 0; // MT7612U uses a fixed channel; no fast hop path.
  config.mt7612u.firmware_dir = firmware;
  // The 0x04 pipe repeatedly stalls after a warm open on the tested
  // 0e8d:7612 Windows device. Use its second data pipe unless comparing.
  const char *use_background = std::getenv("NEKO_MT76X2U_TX_BACKGROUND_PIPE");
  config.mt7612u.tx_background_pipe = !use_background || std::strcmp(use_background, "0") != 0;

  auto radio = driver.CreateRadio(handle, ctx, usb_lock, config);
  if (!radio) {
    logger->error("radio: CreateRadio failed (MT7612U support not built?)");
    libusb_release_interface(handle, iface);
    libusb_close(handle);
    libusb_exit(ctx);
    return 4;
  }

  const SelectedChannel selected{channel, channel_offset_for(channel, width_mhz),
                                 width_from_mhz(width_mhz), 0};
  logger->info("radio: channel {} width {} MHz offset {}", channel, width_mhz,
               (int)selected.ChannelOffset);
  if (stop_requested()) {
    logger->warn("radio: stop requested before InitWrite; exiting");
    radio.reset();
    libusb_release_interface(handle, iface);
    libusb_close(handle);
    libusb_exit(ctx);
    return 0;
  }
  try {
    radio->InitWrite(selected);
  } catch (const std::exception &error) {
    logger->error("radio: bring-up failed: {}", error.what());
    radio.reset();
    libusb_release_interface(handle, iface);
    libusb_close(handle);
    libusb_exit(ctx);
    return 5;
  }
  logger->info("radio: ready on channel {} width {} MHz, tx retry limit {}", channel,
               width_mhz, retry_limit);
  logger->info("radio: tx mode per-frame OFDM 6M (client radiotap may override)");


  // Optional time-limited RX-only self test (no awdld), ported from DropBridge:
  // NEKO_MT76X2U_RX_ONLY_SECONDS>0 proves the chip receives without a client.
  if (rx_seconds > 0) {
    std::atomic<uint64_t> received{0}, good{0};
    std::atomic<bool> rx_failed{false}, rx_ended{false};
    std::thread rx([&] {
      try {
        radio->StartRxLoop([&](const Packet &p) {
          ++received;
          if (!p.RxAtrib.crc_err && p.Data.size() >= 24) ++good;
        });
      } catch (const std::exception &e) {
        logger->error("RX test failed: {}", e.what());
        rx_failed = true;
      }
      rx_ended = true;
    });
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::seconds(std::min(rx_seconds, 120));
    while (!stop_requested() && !rx_failed &&
           std::chrono::steady_clock::now() < deadline)
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    while (!rx_ended) {
      radio->StopRxLoop();
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    rx.join();
    radio->Stop();
    radio.reset();
    logger->info("RX test: frames={} good={} (no client)", received.load(), good.load());
    libusb_release_interface(handle, iface);
    libusb_close(handle);
    libusb_exit(ctx);
    return !rx_failed && good > 0 ? 0 : 6;
  }

  logger->info("radio: serving {} ; waiting for awdld", RADIO_LINK_PIPE_NAME);
  std::fprintf(stderr, "radio: listening on %s\n", RADIO_LINK_PIPE_NAME);

  int exit_code = 0;
  // Accept clients forever: awdld may reconnect without re-paying bring-up.
  while (!stop_requested()) {
    if (!pipe.wait_for_client()) break;
    // "client connected (" is the exact prefix NekoDropService's OnRadioLine
    // watches to mark the AWDL pipe attached; keep it byte-for-byte.
    logger->info("radio: client connected (awdld)");

    FilterState state;
    std::atomic<bool> client_ready{false};
    std::atomic<bool> rx_ended{false};

    const radio_link_hello hello{RADIO_LINK_VERSION, channel,
                                 static_cast<uint8_t>(width_mhz), {0, 0}};
    if (!pipe.send_hello(hello)) {
      logger->error("radio: HELLO write failed");
      pipe.drop_client();
      continue;
    }
    client_ready = true;

    std::thread rx_thread;
    if (!env_flag("NEKO_MT76X2U_NO_RX")) {
      rx_thread = std::thread([&] {
        try {
          radio->StartRxLoop([&](const Packet &packet) {
            on_rx(packet, pipe, state, client_ready);
          });
        } catch (const std::exception &error) {
          logger->error("radio: RX loop died: {}", error.what());
        }
        rx_ended = true;
      });
    }

    std::atomic<uint64_t> tx_sent{0}, tx_failed{0};
    // Client command loop (same message handling as DropBridge's run()).
    while (!stop_requested() && pipe.connected()) {
      radio_link_header header{};
      if (!pipe.read_exact(&header, sizeof(header))) break;
      if (header.length > RADIO_LINK_MAX_PAYLOAD) {
        logger->error("radio: oversized client message ({} bytes)", header.length);
        break;
      }
      std::vector<uint8_t> payload(header.length);
      if (header.length && !pipe.read_exact(payload.data(), payload.size())) break;

      if (header.type == RADIO_LINK_TX) {
        std::vector<uint8_t> prepared;
        if (!mt7612u_profile::prepare_tx(payload, prepared)) {
          ++tx_failed;
          continue;
        }
        if (radio->send_packet(prepared.data(), prepared.size())) ++tx_sent;
        else ++tx_failed;
      } else if (header.type == RADIO_LINK_SET_CHANNEL && payload.size() == 1) {
        const uint8_t previous = radio->GetSelectedChannel().Channel;
        const uint8_t target = payload[0];
        if (target != previous) {
          // Fixed-channel profile: the MT7612U cannot meet social-slot hop
          // deadlines, so reject a hop rather than stall the pipeline.
          logger->warn("radio: channel hop {} -> {} refused (fixed-channel MT7612U profile)",
                       previous, target);
        }
      } else if (header.type == RADIO_LINK_SET_BSSID_FILTER && payload.size() == 6) {
        std::lock_guard<std::mutex> lock(state.mu);
        state.filter.set(payload.data());
        if (state.filter.active()) {
          const auto &b = state.filter.bssid();
          char mac[18];
          std::snprintf(mac, sizeof(mac), "%02x:%02x:%02x:%02x:%02x:%02x", b[0], b[1], b[2],
                        b[3], b[4], b[5]);
          logger->info("radio: BSSID filter set to {}", mac);
        } else {
          logger->info("radio: BSSID filter cleared (all zeros: forward every frame)");
        }
      } else if (header.type == RADIO_LINK_SET_ADDRESS && payload.size() == 6) {
        std::array<uint8_t, 6> own{};
        bool have_bssid = false;
        {
          std::lock_guard<std::mutex> lock(state.mu);
          std::memcpy(state.own.data(), payload.data(), 6);
          state.has_own = true;
          own = state.own;
          have_bssid = state.filter.active();
        }
        logger->info("radio: own address set");
        if (have_bssid) {
          devourer::MacAddr own_mac;
          own_mac.bytes = own;
          if (!radio->SetAckResponder(own_mac))
            logger->error("MT7612U ACK address programming failed");
        }
      } else if (header.type == RADIO_LINK_HELLO) {
        /* radio -> client only */
      } else {
        logger->warn("radio: unknown message type {} length {}", header.type, header.length);
      }
      if (rx_ended.load()) break;
    }

    client_ready = false;
    // "client gone" is the exact line OnRadioLine watches to mark the AWDL pipe
    // detached; keep it as the first token.
    logger->info("radio: client gone");
    logger->info("radio: tx sent {} failed {}; rx cb={} crc={} small={} filtered={} sent={}",
                 tx_sent.load(), tx_failed.load(), g_rx_cb.load(), g_rx_crc.load(),
                 g_rx_small.load(), g_rx_filtered.load(), g_rx_sent.load());

    // Bounded teardown of the RX worker, as in DropBridge.
    radio->StopRxLoop();
    if (rx_thread.joinable()) {
      for (int i = 0; i < 20 && !rx_ended.load(); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
      if (!rx_ended.load()) {
        radio->Stop();
        for (int i = 0; i < 20 && !rx_ended.load(); ++i)
          std::this_thread::sleep_for(std::chrono::milliseconds(100));
      }
      if (rx_ended.load()) {
        rx_thread.join();
      } else {
        // Worker stuck inside the driver; never block the exit path forever.
        logger->warn("radio: rx worker did not return; exiting without teardown");
        rx_thread.detach();
        pipe.drop_client();
        std::fflush(stderr);
        std::_Exit(7);
      }
    }
    pipe.drop_client();
    logger->info("radio: waiting for next client");
  }

  radio->Stop();
  radio.reset();
  libusb_release_interface(handle, iface);
  libusb_close(handle);
  libusb_exit(ctx);
  if (stop_event) CloseHandle(stop_event);
  if (parent_process) CloseHandle(parent_process);
  return exit_code;
}

}  // namespace

int main(int argc, char **argv) {
  SetConsoleCtrlHandler(on_console, TRUE);

  if (argc == 2 && std::strcmp(argv[1], "--probe") == 0) return probe_mt76x2u();
  if (argc == 2 && std::strcmp(argv[1], "--check") == 0) {
    std::puts("MT76x2U USB radio: USB 0e8d:7612; PCIe disabled; named pipe "
              "\\\\.\\pipe\\winawdl-radio v3; fixed 20 MHz channel 6/44/149; "
              "per-frame OFDM 6M; AX200 never opened");
    return 0;
  }

  int channel = argc > 1 ? std::atoi(argv[1]) : env_int("NEKO_MT76X2U_CHANNEL", 44);
  int width = 20;
  for (int i = 2; i < argc; i++) {
    if (std::strcmp(argv[i], "--width") == 0 && i + 1 < argc) width = std::atoi(argv[++i]);
  }
  if (channel < 1 || channel > 196) {
    std::fprintf(stderr, "usage: nekodrop-radio-mt76x2u <channel> [--width 20]\n");
    return 2;
  }
  if (argc == 5 && std::strcmp(argv[4], "--service") == 0) {
    std::thread([] {
      char line[64];
      while (std::fgets(line, sizeof line, stdin)) {
        if (std::strncmp(line, "quit", 4) == 0) break;
      }
      g_stop.store(true);
    }).detach();
  }
  return run(static_cast<uint8_t>(channel), width);
}
