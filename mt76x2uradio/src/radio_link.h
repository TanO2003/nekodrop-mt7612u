/* SPDX-License-Identifier: MIT */
/* Wire protocol between the radio daemon and its client (awdld): an 8-byte
 * header, then `length` payload bytes, little-endian. This is nekodrop's
 * radio link v3, byte-for-byte the same as iwxradio/src/radio_link.h and the
 * version DropBridge's USB radio already spoke; kept as a local copy so the
 * USB daemon compiles without the PCIe iwxradio tree. MIT, so both ends can
 * include it. */
#pragma once
#include <stdint.h>

#define RADIO_LINK_PIPE_NAME "\\\\.\\pipe\\winawdl-radio"
#define RADIO_LINK_VERSION 3u
#define RADIO_LINK_MAX_PAYLOAD 16384u

enum radio_link_type {
  RADIO_LINK_HELLO = 1,           /* radio -> client, once on connect */
  RADIO_LINK_RX = 2,              /* radio -> client: radiotap + 802.11 frame */
  RADIO_LINK_TX = 3,              /* client -> radio: radiotap + 802.11 (no FCS) */
  RADIO_LINK_SET_CHANNEL = 4,     /* client -> radio: one byte, the channel */
  RADIO_LINK_SET_BSSID_FILTER = 5,/* client -> radio: six bytes, filter on addr3 */
  RADIO_LINK_SET_ADDRESS = 6,     /* client -> radio: six bytes, own MAC for HW ACK */
};

struct radio_link_header {
  uint16_t type;
  uint16_t reserved;
  uint32_t length;
};

struct radio_link_hello {
  uint32_t version;
  uint8_t channel;
  uint8_t width_mhz; /* what the radio receives: 20, 40 or 80 */
  uint8_t reserved[2];
};

static_assert(sizeof(radio_link_header) == 8, "wire header must stay 8 bytes");
static_assert(sizeof(radio_link_hello) == 8, "HELLO must stay 8 bytes");
