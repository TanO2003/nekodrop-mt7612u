/* SPDX-License-Identifier: MIT */
#pragma once
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

namespace mt7612u_profile {
constexpr uint16_t vid = 0x0e8d, pid = 0x7612;
inline uint16_t le16(const uint8_t *p) { return p[0] | (uint16_t(p[1]) << 8); }
inline uint32_t le32(const uint8_t *p) {
    return le16(p) | (uint32_t(le16(p + 2)) << 16);
}
// OWL may omit a rate. MT7612U has no session-default SetTxMode: put a
// conservative OFDM 6 Mbps rate in every frame (valid on both bands).
// Rebuild radiotap, retaining the 802.11 body, stripping an explicitly
// included FCS, and requesting hardware ACK only for unicast destinations.
inline bool prepare_tx(std::span<const uint8_t> input, std::vector<uint8_t> &out) {
    out.clear();
    if (input.size() < 8 || input[0] != 0) return false;
    const size_t header = le16(input.data() + 2);
    if (header < 8 || header > input.size()) return false;
    const uint32_t present = le32(input.data() + 4);
    size_t fields = 8;
    uint32_t word = present;
    while (word & 0x80000000u) {
        if (fields + 4 > header) return false;
        word = le32(input.data() + fields);
        fields += 4;
    }
    if (present & 1u) fields = (fields + 7u) / 8u * 8u + 8u; // TSFT
    if (fields > header) return false;
    bool fcs = false;
    if (present & 2u) {
        if (fields >= header) return false;
        const uint8_t flags = input[fields];
        if (flags & (0x20u | 0x40u)) return false; // padded or bad-FCS RX
        fcs = (flags & 0x10u) != 0;
    }
    size_t bytes = input.size() - header;
    if (fcs) {
        if (bytes < 4) return false;
        bytes -= 4;
    }
    if (bytes < 24) return false;
    const auto body = input.subspan(header, bytes);
    // AWDL uses management and data frames, never control-frame injection.
    if ((body[0] & 3u) != 0 || (body[0] & 0x0cu) == 0x04u ||
        (body[0] & 0x0cu) == 0x0cu) return false;
    out = {0, 0, 12, 0, 0x04, 0x80, 0, 0, 12, 0, 0, 0};
    if (body[4] & 1u) out[10] = 0x08; // radiotap TX_NOACK
    out.insert(out.end(), body.begin(), body.end());
    return true;
}
}
