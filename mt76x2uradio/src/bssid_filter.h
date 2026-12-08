// SPDX-License-Identifier: GPL-2.0-only
/*
 * The BSSID filter of radio link v3 (RADIO_LINK_SET_BSSID_FILTER).
 *
 * awdld sends six bytes: the AWDL BSSID 00:25:00:ff:94:73 (owl's AWDL_BSSID).
 * The radio forwards only frames whose address 3 equals it. All zeros clears
 * the filter and forwards everything. Address 3 is at byte offset 16 of the
 * 802.11 MPDU (after frame control, duration, address 1 and address 2), the
 * same offset the reference radio (winawdl_radio.cpp kBssidOffset) uses.
 */
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <span>

class BssidFilter {
public:
  static constexpr size_t kBssidOffset = 16;
  static constexpr size_t kMinFrameBytes = kBssidOffset + 6;

  /* The six bytes from SET_BSSID_FILTER. All zeros clears the filter. */
  void set(const uint8_t *six) {
    std::memcpy(bssid_.data(), six, bssid_.size());
    active_ = false;
    for (uint8_t b : bssid_) active_ |= b != 0;
  }

  bool active() const { return active_; }
  const std::array<uint8_t, 6> &bssid() const { return bssid_; }

  /* Whether a received 802.11 frame (no radiotap) passes the filter. */
  bool passes(std::span<const uint8_t> frame) const {
    if (!active_) return true;
    if (frame.size() < kMinFrameBytes) return false;
    return std::memcmp(frame.data() + kBssidOffset, bssid_.data(), bssid_.size()) == 0;
  }

private:
  std::array<uint8_t, 6> bssid_{};
  bool active_ = false;
};
