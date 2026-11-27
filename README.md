# p2pshare

**Decentralized, end-to-end encrypted peer-to-peer file sharing in C++17.** Files move directly between peers over WebRTC data channels; a small signaling server only introduces them and never sees keys or file data.

```text
$ p2pshare send video.mkv
Share this link:

  p2pshare://192.168.1.20:8000/5d0a8f18#key=B4tjWvIA2qzMQNz4fFCri3_F9xS0NkRDnHgmzNnYrwo

$ p2pshare get "p2pshare://192.168.1.20:8000/5d0a8f18#key=B4tj..."
[transferring] 42.1% 252.6 MB/600.0 MB | down 25.0 MB/s | 2021/4801 chunks | from sender 180.2 MB, 9bc1aa 72.4 MB
```

## Features

| Feature | How it's done |
| --- | --- |
| **WebRTC data channels** | [libdatachannel](https://github.com/paullouisageneau/libdatachannel): ICE (libjuice), DTLS (OpenSSL) and SCTP data channels. File data only ever flows peer-to-peer. |
| **Signaling server** | `p2pshare-signal`, a C++ WebSocket server that introduces peers and relays SDP/ICE. It only sees opaque room and peer ids. |
| **SHA-256 chunk verification** | The sender hashes every 128 KB chunk into a manifest. Each chunk is checked before it's written, whichever peer sent it; peers that send 3 corrupt chunks are blocked. |
| **Zero-knowledge AES-256-GCM** | OpenSSL AES-256-GCM on every frame. The key lives only in the link's `#key=` fragment, and the CLI sends just the room id to the server. Chunk indices are bound as authenticated data. |
| **Multi-peer mesh swarming** | **Partial mesh**, like BitTorrent: each peer keeps about 8 direct links to random peers, so links per peer stay constant however big the room is (rooms allow 5,000 peers). Pull-based: bitfields, `have` announcements, 16 pipelined requests per peer, **rarest-first** chunk selection and **end-game** mode, so the swarm keeps going even after the sender leaves. |
| **Large files (>500 MB) without RAM limits** | Verified chunks are written at their offset in a pre-sized `.part` file, so memory stays flat. A 600 MB transfer peaked at **27 MB** RSS. |
| **Churn recovery and auto-resume** | The verified-chunk bitfield is saved next to the download after flushing the `.part` file. Restarts resume from the last verified chunk, broken links retry with backoff, crashed peers are detected within seconds, peers survive signaling-server outages, and a restarted sender reclaims its room with `--resume`. |

## Architecture

```text
  p2pshare send ─┐                         ┌─ p2pshare get (peer B)
                 │   WebSocket (JSON)      │
                 ├──► p2pshare-signal ◄────┤      only room/peer ids,
                 │   rooms, SDP/ICE relay  │      never keys or data
                 │                         │
                 └════ WebRTC data channels (DTLS/SCTP) ════┘
                     AES-256-GCM frames, partial mesh
                                   ║
                             p2pshare get (peer C)
```

**Threading model.** libdatachannel invokes callbacks on its own network threads. Every callback only posts a task to a single-threaded **event loop** (`core/event_loop.*`), so the whole swarm state is touched by one thread: no locks and no data races. Callbacks from replaced connections are ignored by link id.

**Wire protocol.** Every frame is encrypted:

| Frame | Layout |
| --- | --- |
| control | `[0x01][IV 12][AES-GCM(JSON) + tag 16]`, AAD = `"control"` |
| chunk | `[0x02][index u32 BE][IV 12][AES-GCM(chunk) + tag 16]`, AAD = index |

Control messages are `hello` (peer id, run nonce, file id, bitfield), `meta`, `manifest` (chunk hashes), `bitfield`, `have` and `request`.

**Reconnects.** If two peers send each other offers at the same moment ("glare"), the lower id's offer wins and the other is dropped. A per-run nonce tells a restarted peer apart from one that merely reconnected to the signaling server, so healthy links aren't torn down.

## Scaling: partial mesh + rarest-first

A full mesh needs n(n−1)/2 connections, which doesn't scale. Instead the swarm works like BitTorrent:

| Mechanism | How it works |
| --- | --- |
| **Random peer samples** | Joining returns a random sample of 20 peers, not the whole room; peers ask for more (`get-peers`) when they need neighbours. The server never broadcasts joins/leaves to the whole room, only to a peer's past contacts. |
| **Constant links per peer** | Each peer keeps `--neighbours` links (default 8) and accepts incoming ones up to 1.5× that; beyond it, offers get a `busy` reply and the offerer picks someone else. |
| **Link rotation** | A link where neither side has a chunk the other needs is dropped after 15 s, freeing the slot for a useful peer. Finished receivers stop looking for neighbours and just serve those who connect. |
| **Rarest-first** | Each peer counts how many neighbours hold every chunk and requests the rarest first, with its own random order among equally rare chunks (`core/picker.hpp`). Different peers end up with different chunks, so the swarm finishes even if the sender leaves early. |
| **End-game** | When every missing chunk is already requested, the last few (≤ 64) are requested from other peers too, so one slow peer can't hold up the finish. |

## Building

Requires a C++17 compiler, CMake ≥ 3.20, Ninja, OpenSSL and nlohmann-json. libdatachannel v0.24.6 is fetched and built automatically.

**Windows (MSYS2 UCRT64):**

```bash
pacman -S mingw-w64-ucrt-x86_64-{gcc,cmake,ninja,openssl,nlohmann-json}
bash build.sh          # from an MSYS2 UCRT64 shell, in the repo root
```

The executables are statically linked, so they run from any Windows terminal with no DLLs.

**Linux:**

```bash
sudo apt install g++ cmake ninja-build libssl-dev nlohmann-json3-dev git
bash build.sh
```

Output: `build/p2pshare`, `build/p2pshare-signal`, `build/p2pshare-tests`.

## Usage

```bash
# 1. Start the signaling server (any machine all peers can reach)
p2pshare-signal --port 8000                      # --max-peers N (default 5000); --cert/--key for wss://

# 2. Share a file; prints the invite link
p2pshare send ./video.mkv --server ws://192.168.1.20:8000

# 3. On any number of other machines
p2pshare get "p2pshare://192.168.1.20:8000/<room>#key=<key>" --out ~/Downloads
```

| Option | Meaning |
| --- | --- |
| `send --server <ws-url>` | Signaling server (default `ws://127.0.0.1:8000`) |
| `send --resume <link>` | Sender restarted: same file, same room and key, so peers continue |
| `get --out <dir>` | Download directory (default: current directory) |
| `get --exit-when-done` | Quit after the download instead of seeding |
| `--neighbours N` | Direct links to keep (default 8; accepts up to 1.5×) |
| `--ice <url>` | Extra STUN/TURN server, e.g. `turn:user:pass@host:3478` |

To resume an interrupted download, run the same `get` command again with the same `--out`.

## Tests

```bash
build/p2pshare-tests       # unit tests: FIPS 180-2 SHA-256 and NIST AES-256-GCM vectors, rarest-first,
                           # frames, bitfield, links, manifest, file-name sanitizing
bash tests/e2e.sh          # end-to-end with real processes and real WebRTC
```

`e2e.sh` results (200 MB file unless noted, Windows 11, localhost):

```text
PASS  unit tests (57 checks, 0 failed)
PASS  wrong key is rejected
PASS  mesh: two peers byte-identical; third peer received from sender 144.5 MB, 30e42f 55.5 MB
PASS  receiver crash at 692 chunks -> 'Resuming: 669 of 1601'
PASS  sender crash at 686 chunks: receiver paused, then resumed (never below 686)
PASS  signaling server killed at 23%: reached 86% without it, then finished
PASS  partial mesh: 12/12 receivers byte-identical in a 13-peer swarm; max links per peer 5 (limit 5); 24 received from other receivers
PASS  rarest-first: sender killed after sending 186% of the file; 4/4 receivers still finished from each other
```

The partial-mesh test runs 13 processes with `--neighbours 3` (accepting at most 5 links) on a 30 MB file. The rarest-first test kills the sender once it has uploaded about 1.5x a 100 MB file (the check runs every 0.1 s, so it fired at 186%): the four receivers had each fetched different chunks, so together they held the whole file and finished without it.

Crashes are simulated with hard kills. Progress is saved every second, so a crash re-downloads at most about one second's worth of chunks.

## Source Layout

```text
p2pshare/
├── CMakeLists.txt, build.sh
├── src/core/
│   ├── crypto.*        AES-256-GCM, SHA-256, random ids (OpenSSL)
│   ├── protocol.*      encrypted frame format
│   ├── manifest.*      chunk hashing, file metadata, name sanitizing
│   ├── bitfield.*      verified-chunk sets
│   ├── link.*          p2pshare:// share links
│   ├── event_loop.*    single-threaded task loop
│   ├── signaling.*     WebSocket client with reconnect/backoff
│   ├── storage.*       source reader + positional-write .part file
│   ├── resume.*        persisted resume state
│   ├── picker.hpp      rarest-first and end-game chunk selection
│   └── swarm.*         partial mesh, scheduling, verification, seeding, churn recovery
├── src/server/main.cpp p2pshare-signal
├── src/cli/main.cpp    p2pshare send / get
└── tests/              unit tests + end-to-end script
```

## Limitations

- The signaling server is needed to discover peers; established transfers continue without it.
- Large swarms were tested with 13 processes on one machine; rooms allow 5,000 peers, but behaviour at that scale is untested.
- Peers behind strict NATs need a TURN server (`--ice turn:...`).
