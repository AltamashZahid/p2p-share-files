#pragma once
// ---------------------------------------------------------------------------
// Chunk selection.
//
// Rarest-first: request the chunks that the fewest of our neighbours have.
// Chunks then spread evenly through the swarm, so different peers hold
// different chunks and the swarm can finish even if the original sender leaves
// early. Ties (e.g. at the start, when only the sender has anything) are broken
// by a per-peer pseudo-random order, so peers don't all ask for the same chunks.
//
// End-game: once every missing chunk is already requested, the last few are
// also requested from other peers, so one slow peer can't hold up the finish.
// ---------------------------------------------------------------------------

#include <algorithm>
#include <cstdint>
#include <utility>
#include <vector>

#include "core/bitfield.hpp"

namespace p2p {

/** Deterministic pseudo-random value for (index, seed): a per-peer shuffle without storing one. */
inline uint32_t tieBreak(uint32_t index, uint64_t seed) {
  uint64_t x = seed + 0x9E3779B97F4A7C15ULL * (uint64_t{index} + 1);  // splitmix64
  x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
  x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
  return static_cast<uint32_t>(x ^ (x >> 31));
}

namespace detail {
/** The `count` candidates with the smallest keys, smallest first. */
inline std::vector<uint32_t> takeLowest(std::vector<std::pair<uint64_t, uint32_t>>& candidates, size_t count) {
  if (candidates.size() > count) {
    std::nth_element(candidates.begin(), candidates.begin() + static_cast<long>(count), candidates.end());
    candidates.resize(count);
  }
  std::sort(candidates.begin(), candidates.end());
  std::vector<uint32_t> picked;
  picked.reserve(candidates.size());
  for (const auto& candidate : candidates) picked.push_back(candidate.second);
  return picked;
}
}  // namespace detail

/**
 * Up to `count` chunks to request from one peer: chunks it has, we lack, and
 * nobody is fetching yet (`requested(i)` is false), rarest first.
 * `availability[i]` = how many of our neighbours have chunk i.
 */
template <typename Requested>
std::vector<uint32_t> pickRarest(const Bitfield& mine, const Bitfield& theirs,
                                 const std::vector<uint16_t>& availability, Requested&& requested, size_t count,
                                 uint64_t seed) {
  if (count == 0) return {};
  std::vector<std::pair<uint64_t, uint32_t>> candidates;
  for (uint32_t i = 0; i < mine.size(); ++i) {
    if (mine.has(i) || !theirs.has(i) || requested(i)) continue;
    const uint64_t rarity = i < availability.size() ? availability[i] : 0;
    candidates.emplace_back((rarity << 32) | tieBreak(i, seed), i);
  }
  return detail::takeLowest(candidates, count);
}

/**
 * End-game: up to `count` chunks this peer has that we still lack and haven't
 * asked *this* peer for, even if another peer is already fetching them.
 */
template <typename AskedThisPeer>
std::vector<uint32_t> pickEndgame(const Bitfield& mine, const Bitfield& theirs, AskedThisPeer&& askedThisPeer,
                                  size_t count, uint64_t seed) {
  if (count == 0) return {};
  std::vector<std::pair<uint64_t, uint32_t>> candidates;
  for (uint32_t i = 0; i < mine.size(); ++i) {
    if (mine.has(i) || !theirs.has(i) || askedThisPeer(i)) continue;
    candidates.emplace_back(tieBreak(i, seed), i);
  }
  return detail::takeLowest(candidates, count);
}

}  // namespace p2p
