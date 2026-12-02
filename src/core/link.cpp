#include "core/link.hpp"

namespace p2p {

bool isValidId(std::string_view id) {
  if (id.size() < 4 || id.size() > 64) return false;
  for (char c : id) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                    c == '-' || c == '_';
    if (!ok) return false;
  }
  return true;
}

std::optional<ShareLink> parseShareLink(std::string_view text) {
  ShareLink link;
  std::string_view rest;
  if (text.rfind("p2pshare://", 0) == 0) {
    rest = text.substr(11);
    link.serverUrl = "ws://";
  } else if (text.rfind("p2pshares://", 0) == 0) {
    rest = text.substr(12);
    link.serverUrl = "wss://";
  } else {
    return std::nullopt;
  }

  const size_t hash = rest.find('#');
  if (hash == std::string_view::npos) return std::nullopt;
  std::string_view fragment = rest.substr(hash + 1);
  rest = rest.substr(0, hash);

  const size_t slash = rest.find('/');
  if (slash == std::string_view::npos || slash == 0) return std::nullopt;
  link.serverUrl += std::string(rest.substr(0, slash));
  link.roomId = std::string(rest.substr(slash + 1));
  if (!isValidId(link.roomId)) return std::nullopt;

  // Fragment parameters: key=<key>[&id=<fileId>], in any order; unknown ones are ignored.
  while (!fragment.empty()) {
    const size_t amp = fragment.find('&');
    const std::string_view param = fragment.substr(0, amp);
    if (param.rfind("key=", 0) == 0) link.keyString = std::string(param.substr(4));
    else if (param.rfind("id=", 0) == 0) link.fileId = std::string(param.substr(3));
    fragment = amp == std::string_view::npos ? std::string_view() : fragment.substr(amp + 1);
  }
  if (link.keyString.empty()) return std::nullopt;
  if (!link.fileId.empty() && !isValidFileId(link.fileId)) return std::nullopt;
  return link;
}

bool isValidFileId(std::string_view id) {
  if (id.size() != 32) return false;
  for (char c : id) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
  }
  return true;
}

std::string buildShareLink(const ShareLink& link) {
  std::string_view server = link.serverUrl;
  std::string scheme = "p2pshare://";
  if (server.rfind("wss://", 0) == 0) {
    scheme = "p2pshares://";
    server.remove_prefix(6);
  } else if (server.rfind("ws://", 0) == 0) {
    server.remove_prefix(5);
  }
  while (!server.empty() && server.back() == '/') server.remove_suffix(1);
  std::string text = scheme + std::string(server) + "/" + link.roomId + "#key=" + link.keyString;
  if (!link.fileId.empty()) text += "&id=" + link.fileId;
  return text;
}

}  // namespace p2p
