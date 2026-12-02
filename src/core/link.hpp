#pragma once
// ---------------------------------------------------------------------------
// Share links:   p2pshare://<signaling host>:<port>/<roomId>#key=<base64url AES key>&id=<fileId>
//                p2pshares://...   (same, but the signaling server uses TLS / wss)
//
// The room id tells peers which room to join on the signaling server. The key
// sits in the fragment and is only ever used locally: peers send the room id
// to the server, never the key, so the server can't decrypt anything.
//
// `id` pins the exact file: it is the fileId (hash of all chunk hashes), so a
// receiver only accepts a file list whose hashes add up to it. Without it, a
// peer that has the link could hand out a fake file list first.
// ---------------------------------------------------------------------------

#include <optional>
#include <string>
#include <string_view>

namespace p2p {

struct ShareLink {
  std::string serverUrl;  // ws://host:port or wss://host:port
  std::string roomId;
  std::string keyString;
  std::string fileId;  // optional (older links): 32 lowercase hex characters
};

std::optional<ShareLink> parseShareLink(std::string_view text);
std::string buildShareLink(const ShareLink& link);

/** Room and peer ids: 4-64 characters of [A-Za-z0-9_-]. */
bool isValidId(std::string_view id);

/** File ids: 32 lowercase hex characters (first half of a SHA-256). */
bool isValidFileId(std::string_view id);

}  // namespace p2p
