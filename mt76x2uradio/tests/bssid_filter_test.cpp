// SPDX-License-Identifier: GPL-2.0-only
// Offline checks of the BSSID filter (radio link v3 SET_BSSID_FILTER).
#include "bssid_filter.h"

#include <cstdio>
#include <cstdlib>

#define REQUIRE(x)                                                        \
  do {                                                                    \
    if (!(x)) {                                                           \
      std::fprintf(stderr, "line %d: %s\n", __LINE__, #x);                \
      std::exit(1);                                                       \
    }                                                                     \
  } while (0)

namespace {

// The AWDL BSSID awdld sends (owl src/frame.h AWDL_BSSID).
constexpr uint8_t kAwdlBssid[6] = {0x00, 0x25, 0x00, 0xff, 0x94, 0x73};
constexpr uint8_t kOtherBssid[6] = {0x02, 0x11, 0x22, 0x33, 0x44, 0x55};

// An AWDL action frame: management / action, destination the AWDL multicast
// address, source a peer, address 3 the AWDL BSSID, then the Apple AWDL
// category (0x7f), OUI 00:17:f2 and type 0x08 (the layout mtk main.cpp's test
// frame uses).
constexpr uint8_t kAwdlAction[] = {
    0xd0, 0x00,                          // frame control: action
    0x00, 0x00,                          // duration
    0x00, 0x25, 0x00, 0xff, 0x94, 0x73,  // address 1 (AWDL multicast)
    0x02, 0x79, 0x22, 0xaa, 0xbb, 0xcc,  // address 2 (peer)
    0x00, 0x25, 0x00, 0xff, 0x94, 0x73,  // address 3 (AWDL BSSID)
    0x10, 0x00,                          // sequence control
    0x7f, 0x00, 0x17, 0xf2, 0x08,        // category, OUI, AWDL type
    0x00, 0x00, 0x00,                    // body
};

// The same frame sent by a different BSS: address 3 is not the AWDL BSSID.
uint8_t kOtherBssAction[sizeof(kAwdlAction)];

} // namespace

int main() {
  std::memcpy(kOtherBssAction, kAwdlAction, sizeof(kAwdlAction));
  std::memcpy(kOtherBssAction + BssidFilter::kBssidOffset, kOtherBssid, 6);
  const std::span<const uint8_t> action(kAwdlAction, sizeof(kAwdlAction));
  const std::span<const uint8_t> other(kOtherBssAction, sizeof(kOtherBssAction));

  // Offset: address 3 starts at byte 16 of the MPDU.
  REQUIRE(BssidFilter::kBssidOffset == 16);
  REQUIRE(std::memcmp(action.data() + 16, kAwdlBssid, 6) == 0);

  // Unset filter forwards everything, including a short frame.
  BssidFilter none;
  REQUIRE(!none.active());
  REQUIRE(none.passes(action));
  REQUIRE(none.passes(other));

  // Set to the AWDL BSSID: the AWDL action frame passes, the other BSS does not.
  BssidFilter awdl;
  awdl.set(kAwdlBssid);
  REQUIRE(awdl.active());
  REQUIRE(awdl.passes(action));
  REQUIRE(!awdl.passes(other));

  // A frame too short to carry address 3 is refused, not read past its end.
  REQUIRE(!awdl.passes(action.first(BssidFilter::kMinFrameBytes - 1)));
  REQUIRE(awdl.passes(action.first(BssidFilter::kMinFrameBytes)));

  // All-zero clears the filter: back to forwarding everything.
  const uint8_t zeros[6] = {};
  awdl.set(zeros);
  REQUIRE(!awdl.active());
  REQUIRE(awdl.passes(other));

  // A non-zero set on a filter that was active replaces the BSSID.
  awdl.set(kOtherBssid);
  REQUIRE(awdl.passes(other));
  REQUIRE(!awdl.passes(action));

  std::puts("bssid filter: AWDL action frame passes, other BSS filtered, zero clears");
  return 0;
}
