/**
 * @file tests/unit/test_stream.cpp
 * @brief Test src/stream.*
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <array>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

// local includes
#include <src/network.h>

namespace stream {
  std::vector<uint8_t> concat_and_insert(uint64_t insert_size, uint64_t slice_size, const std::string_view &data1, const std::string_view &data2);
  std::optional<std::pair<std::uint16_t, std::string_view>> parse_control_packet(const ENetPacket &packet);
  std::optional<std::pair<int, int>> parse_dynamic_resolution_request(std::string_view payload);
  std::array<std::uint8_t, 12> encode_resolution_change_message(std::uint32_t width, std::uint32_t height);
}  // namespace stream

TEST(ConcatAndInsertTests, ConcatNoInsertionTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(0, 2, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {'a', 'b', 'c', 'd', 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ConcatAndInsertTests, ConcatLargeStrideTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(1, sizeof(b1) + sizeof(b2) + 1, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {0, 'a', 'b', 'c', 'd', 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ConcatAndInsertTests, ConcatSmallStrideTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(1, 1, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {0, 'a', 0, 'b', 0, 'c', 0, 'd', 0, 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ControlPacketTests, RejectsZeroLengthPacket) {
  net::packet_t packet {enet_packet_create(nullptr, 0, 0)};

  ASSERT_NE(packet, nullptr);
  EXPECT_EQ(packet->data, nullptr);
  EXPECT_EQ(stream::parse_control_packet(*packet), std::nullopt);
}

TEST(ControlPacketTests, RejectsOneBytePacket) {
  const std::uint8_t data {0x06};
  net::packet_t packet {enet_packet_create(&data, sizeof(data), 0)};

  ASSERT_NE(packet, nullptr);
  EXPECT_EQ(stream::parse_control_packet(*packet), std::nullopt);
}

TEST(ControlPacketTests, AcceptsTypeWithoutPayload) {
  const std::array<std::uint8_t, 2> data {0x06, 0x02};
  net::packet_t packet {enet_packet_create(data.data(), data.size(), 0)};

  ASSERT_NE(packet, nullptr);
  auto message = stream::parse_control_packet(*packet);
  ASSERT_TRUE(message);
  EXPECT_EQ(message->first, 0x0206);
  EXPECT_TRUE(message->second.empty());
}

TEST(ControlPacketTests, AcceptsTypeAndPayload) {
  const std::array<std::uint8_t, 5> data {0x06, 0x02, 'a', 'b', 'c'};
  net::packet_t packet {enet_packet_create(data.data(), data.size(), 0)};

  ASSERT_NE(packet, nullptr);
  auto message = stream::parse_control_packet(*packet);
  ASSERT_TRUE(message);
  EXPECT_EQ(message->first, 0x0206);
  EXPECT_EQ(message->second, "abc");
}

namespace {
  std::string make_dynamic_param_payload(std::int32_t param_type, std::int32_t width, std::int32_t height) {
    std::string buf(12, '\0');
    auto write_le = [&](std::size_t offset, std::int32_t value) {
      const auto raw = static_cast<std::uint32_t>(value);
      buf[offset] = static_cast<char>(raw & 0xFFu);
      buf[offset + 1] = static_cast<char>((raw >> 8) & 0xFFu);
      buf[offset + 2] = static_cast<char>((raw >> 16) & 0xFFu);
      buf[offset + 3] = static_cast<char>((raw >> 24) & 0xFFu);
    };
    write_le(0, param_type);
    write_le(4, width);
    write_le(8, height);
    return buf;
  }
}  // namespace

TEST(DynamicResolutionTests, ParsesValidLandscapePortraitAndOddAlignedRequests) {
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 3040, 1904)), std::make_pair(3040, 1904));
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 1488, 2266)), std::make_pair(1488, 2266));
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 2266, 1488)), std::make_pair(2266, 1488));
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 1179, 2556)), std::make_pair(1178, 2556));
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 640, 480)), std::make_pair(640, 480));
}

TEST(DynamicResolutionTests, RejectsInvalidAndNonResolutionDynamicRequests) {
  EXPECT_EQ(stream::parse_dynamic_resolution_request(std::string(11, '\0')), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(1, 1920, 1080)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(-1, 1920, 1080)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 0, 1080)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, -1920, 1080)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 639, 480)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 640, 479)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 7682, 1080)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 1920, 4322)), std::nullopt);
  EXPECT_EQ(stream::parse_dynamic_resolution_request(make_dynamic_param_payload(0, 7680, 4320)), std::nullopt);
}

TEST(DynamicResolutionTests, EncodesResolutionChangeNotificationInLittleEndian) {
  const auto bytes = stream::encode_resolution_change_message(2266, 1488);
  // Header: type=0x5507 (LE: 07 55), payloadLength=8 (LE: 08 00)
  // Payload: width=2266 (0x000008DA -> DA 08 00 00), height=1488 (0x000005D0 -> D0 05 00 00)
  const std::array<std::uint8_t, 12> expected {
    0x07,
    0x55,
    0x08,
    0x00,
    0xDA,
    0x08,
    0x00,
    0x00,
    0xD0,
    0x05,
    0x00,
    0x00,
  };
  EXPECT_EQ(bytes, expected);
}
