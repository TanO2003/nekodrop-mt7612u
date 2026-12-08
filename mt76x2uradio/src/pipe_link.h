// SPDX-License-Identifier: GPL-2.0-only
/*
 * Minimal server end of the radio link v3 named pipe for the MT76x2U daemon.
 *
 * nekodrop's awdld connects to \\.\pipe\winawdl-radio (radio_link.h v3) just
 * as it does for the Intel / Realtek / MediaTek-PCIe radios. The iwxradio /
 * mtradio PipeServer couples a shared-memory data plane (radio_shm.h) and the
 * iwxradio platform layer that are written for the PCIe stack; this daemon is
 * a USB backend, so it carries its own small, self-contained pipe server with
 * the same wire protocol and no shared-memory path. One client at a time,
 * overlapped so one thread reads while another writes.
 *
 * shortcut: no shared-memory RX/TX ring, so very high frame rates pay a
 * ReadFile/WriteFile per batch. Fine at MT7612U rates; revisit (reuse
 * iwxradio/src/radio_shm.h) only if a profiled transfer is pipe-bound.
 */
#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <sddl.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <functional>
#include <mutex>
#include <span>
#include <string>
#include <vector>

#include "radio_link.h"

class PipeServer {
public:
  /* `stopping` is polled while an operation waits, so a blocked read or
   * connect ends soon after the daemon is asked to stop. */
  PipeServer(const std::string &name, std::function<bool()> stopping)
      : _stopping(std::move(stopping)) {
    SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, FALSE};
    PSECURITY_DESCRIPTOR sd = nullptr;
    // Who may connect. In nekodrop's service both the radio and awdld run as
    // LocalSystem, so SYSTEM + Administrators is enough and is the tight ACL
    // nekodrop's own radios use. Run by hand from an elevated admin shell (the
    // receive-test harness), the client is not SYSTEM, so also grant the
    // creating process's own user; otherwise CreateFile from awdld fails with
    // ERROR_ACCESS_DENIED (5). Everyone is never granted.
    std::string sddl = "D:P(A;;GA;;;SY)(A;;GA;;;BA)";
    if (std::string user = current_user_sid(); !user.empty() && user != "S-1-5-18")
      sddl += "(A;;GA;;;" + user + ")";
    if (ConvertStringSecurityDescriptorToSecurityDescriptorA(
            sddl.c_str(), SDDL_REVISION_1, &sd, nullptr)) {
      sa.lpSecurityDescriptor = sd;
      _handle = CreateNamedPipeA(name.c_str(),
                                 PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED |
                                     FILE_FLAG_FIRST_PIPE_INSTANCE,
                                 PIPE_TYPE_BYTE | PIPE_READMODE_BYTE |
                                     PIPE_REJECT_REMOTE_CLIENTS,
                                 1, kBufferBytes, kBufferBytes, 0, &sa);
      LocalFree(sd);
    }
    _read_event = CreateEventA(nullptr, TRUE, FALSE, nullptr);
    _write_event = CreateEventA(nullptr, TRUE, FALSE, nullptr);
  }

  /* The current process user's SID as a string, or "" on failure. */
  static std::string current_user_sid() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return {};
    DWORD len = 0;
    GetTokenInformation(token, TokenUser, nullptr, 0, &len);
    std::vector<uint8_t> buf(len);
    std::string result;
    if (len && GetTokenInformation(token, TokenUser, buf.data(), len, &len)) {
      auto *tu = reinterpret_cast<TOKEN_USER *>(buf.data());
      char *str = nullptr;
      if (ConvertSidToStringSidA(tu->User.Sid, &str) && str) {
        result = str;
        LocalFree(str);
      }
    }
    CloseHandle(token);
    return result;
  }
  ~PipeServer() {
    if (_handle != INVALID_HANDLE_VALUE) CloseHandle(_handle);
    if (_read_event) CloseHandle(_read_event);
    if (_write_event) CloseHandle(_write_event);
  }
  PipeServer(const PipeServer &) = delete;
  PipeServer &operator=(const PipeServer &) = delete;

  bool valid() const { return _handle != INVALID_HANDLE_VALUE; }
  bool connected() const { return _connected; }

  /* Waits for a single client to connect. */
  bool wait_for_client() {
    OVERLAPPED io{};
    io.hEvent = _read_event;
    if (!ConnectNamedPipe(_handle, &io)) {
      const DWORD error = GetLastError();
      if (error == ERROR_IO_PENDING) {
        DWORD ignored = 0;
        if (!finish(io, ignored)) return false;
      } else if (error != ERROR_PIPE_CONNECTED && error != ERROR_NO_DATA) {
        return false;
      }
    }
    return true;
  }

  /* Frees the single pipe instance for the next client. */
  void drop_client() {
    _connected = false;
    _taken = _filled = 0;
    DisconnectNamedPipe(_handle);
  }

  bool read_exact(void *data, DWORD length) {
    auto *bytes = static_cast<uint8_t *>(data);
    while (length > 0) {
      if (_taken == _filled && !refill()) return false;
      const DWORD step = (std::min)(length, _filled - _taken);
      std::memcpy(bytes, _in.data() + _taken, step);
      _taken += step;
      bytes += step;
      length -= step;
    }
    return true;
  }

  // Publish the connection only after HELLO so RX cannot precede it.
  bool send_hello(const radio_link_hello &hello) {
    struct {
      radio_link_header header;
      radio_link_hello hello;
    } msg{{RADIO_LINK_HELLO, 0, sizeof(hello)}, hello};
    static_assert(sizeof(msg) == sizeof(msg.header) + sizeof(hello));
    _connected = write_all(&msg, sizeof(msg));
    return _connected;
  }

  /* Sends one framed message (header + payload) to the client. Thread-safe
   * against other sends; the read path never writes. */
  bool send(radio_link_type type, std::span<const uint8_t> payload) {
    if (!_connected) return false;
    std::lock_guard<std::mutex> lock(_write_mutex);
    if (!_connected) return false;
    const radio_link_header header{static_cast<uint16_t>(type), 0,
                                   static_cast<uint32_t>(payload.size())};
    std::vector<uint8_t> buf(sizeof(header) + payload.size());
    std::memcpy(buf.data(), &header, sizeof(header));
    if (!payload.empty())
      std::memcpy(buf.data() + sizeof(header), payload.data(), payload.size());
    return write_all(buf.data(), static_cast<DWORD>(buf.size()));
  }

private:
  static constexpr DWORD kBufferBytes = 1 << 18; /* 256 KiB pipe buffer */
  static constexpr DWORD kStopPollMs = 100;

  bool disconnect() {
    _connected = false;
    return false;
  }

  /* Reads all the client has written so far, waiting for the first byte. */
  bool refill() {
    OVERLAPPED io{};
    io.hEvent = _read_event;
    DWORD got = 0;
    if (!ReadFile(_handle, _in.data(), kBufferBytes, &got, &io) &&
        (GetLastError() != ERROR_IO_PENDING || !finish(io, got)))
      return disconnect();
    if (got == 0) return disconnect();
    _taken = 0;
    _filled = got;
    return true;
  }

  bool finish(OVERLAPPED &io, DWORD &transferred) {
    while (WaitForSingleObject(io.hEvent, kStopPollMs) == WAIT_TIMEOUT) {
      if (_stopping()) {
        CancelIoEx(_handle, &io);
        GetOverlappedResult(_handle, &io, &transferred, TRUE);
        return false;
      }
    }
    return GetOverlappedResult(_handle, &io, &transferred, FALSE) != 0;
  }

  bool write_all(const void *data, DWORD length) {
    auto *bytes = static_cast<const uint8_t *>(data);
    while (length > 0) {
      OVERLAPPED io{};
      io.hEvent = _write_event;
      DWORD put = 0;
      if (!WriteFile(_handle, bytes, length, &put, &io) &&
          (GetLastError() != ERROR_IO_PENDING || !finish(io, put)))
        return disconnect();
      bytes += put;
      length -= put;
    }
    return true;
  }

  std::function<bool()> _stopping;
  HANDLE _handle = INVALID_HANDLE_VALUE;
  HANDLE _read_event = nullptr;
  HANDLE _write_event = nullptr;
  std::atomic<bool> _connected{false};
  std::mutex _write_mutex;
  std::vector<uint8_t> _in = std::vector<uint8_t>(kBufferBytes);
  DWORD _taken = 0, _filled = 0;
};
