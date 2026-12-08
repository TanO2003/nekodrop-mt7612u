/* SPDX-License-Identifier: MIT */
#include "mt7612u_profile.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#define REQUIRE(x) do { if (!(x)) { std::fprintf(stderr, "line %d: %s\n", __LINE__, #x); std::exit(1); } } while (0)
int main() {
    std::vector<uint8_t> p(8 + 26, 0), out;
    p[2] = 8; p[8] = 0x88; p[12] = 0x02; // QoS unicast
    REQUIRE(mt7612u_profile::prepare_tx(p, out));
    REQUIRE(out.size() == 12 + 26 && out[8] == 12 && out[10] == 0);
    REQUIRE(std::equal(p.begin() + 8, p.end(), out.begin() + 12));
    p[12] = 0xff;
    REQUIRE(mt7612u_profile::prepare_tx(p, out) && out[10] == 8);
    p[2] = 255;
    REQUIRE(!mt7612u_profile::prepare_tx(p, out) && out.empty());
    p[2] = 8; p[7] = 0x80; // truncated extended bitmap
    REQUIRE(!mt7612u_profile::prepare_tx(p, out));
    p[7] = 0; p[8] = 0x04; // control frame
    REQUIRE(!mt7612u_profile::prepare_tx(p, out));
    std::vector<uint8_t> f(9 + 24 + 4, 0);
    f[2] = 9; f[4] = 2; f[8] = 0x10; f[9] = 0xd0;
    REQUIRE(mt7612u_profile::prepare_tx(f, out) && out.size() == 36);
    f[8] = 0x40;
    REQUIRE(!mt7612u_profile::prepare_tx(f, out));
    std::puts("MT7612U: rate, ACK policy, frame preservation, FCS and malformed input passed");
}
