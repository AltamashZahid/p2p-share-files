# p2pshare

[![CI](https://github.com/AltamashZahid/p2p-share-files/actions/workflows/ci.yml/badge.svg)](https://github.com/AltamashZahid/p2p-share-files/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Decentralized, end-to-end encrypted peer-to-peer file sharing in C++17.** Files move directly between peers over WebRTC data channels; a small signaling server only introduces them and never sees keys or file data.

```text
$ p2pshare send video.mkv
Share this link:

  p2pshare://192.168.1.20:8000/5d0a8f18#key=B4tjWvIA2qzMQNz4fFCri3_F9xS0NkRDnHgmzNnYrwo&id=421a5f37f0045d86458c1a938429d355

$ p2pshare get "p2pshare://192.168.1.20:8000/5d0a8f18#key=B4tj...&id=421a5f37..."
[transferring] 42.1% 252.6 MB/600.0 MB | down 9.1 MB/s | 2021/4801 chunks | 3 peers | from sender 180.2 MB, 9bc1aa 72.4 MB
```

## Features

| Feature | How it's done |
| --- | --- |
| **WebRTC data channels** | [libdatachannel](https://github.com/paullouisageneau/libdatachannel): ICE (libjuice), DTLS (OpenSSL) and SCTP data channels. File data only ever flows peer-to-peer. |
| **Signaling server** | `p2pshare-signal`, a C++ WebSocket server that introduces peers and relays SDP/ICE. It only sees opaque room and peer ids. |
| **SHA-256 chunk verification** | The sender hashes every 128 KB chunk into a manifest. Each chunk is checked before it's written, whichever peer sent it; peers that send 3 corrupt chunks are blocked. |
| **Zero-knowledge AES-256-GCM via URL-hash key** | OpenSSL AES-256-GCM on every frame. The key lives only in the link's `#key=` fragment (after the `#`), and the CLI sends just the room id to the server, so the server never has the key. Chunk indices are bound as authenticated data, and the link's `id=` pins the exact file. "Zero-knowledge" here means the server can't decrypt anything; see the [security model](#security-model). |
| **Multi-peer mesh swarming** | **Partial mesh**, like BitTorrent: each peer keeps about 8 direct links to random peers, so links per peer stay constant however big the room is (rooms allow 5,000 peers). Pull-based: bitfields, `have` announcements, 16 pipelined requests per peer, **rarest-first** chunk selection and **end-game** mode, so the swarm keeps going even after the sender leaves. |
| **500 MB+ files streamed to disk at ~27 MB RAM** | Verified chunks are written at their offset in a pre-sized `.part` file, so memory doesn't grow with file size. A 600 MB transfer peaked at **27 MB** RSS; see [performance](#performance). |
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

## How a transfer works

**1. Joining and connecting.** The signaling server only relays setup messages; everything after the data channel opens is peer-to-peer and encrypted.

```mermaid
sequenceDiagram
    participant S as Sender (p2pshare send)
    participant Sig as Signaling server
    participant R as Receiver (p2pshare get)

    S->>S: hash every 128 KB chunk (manifest, fileId)
    S->>Sig: create-room {roomId, peerId}
    Note over S: prints p2pshare://host/room#key=K&id=fileId
    R->>Sig: join-room {roomId, peerId}  (never the key)
    Sig-->>R: random sample of up to 20 peers
    R->>Sig: signal: SDP offer + ICE candidates
    Sig->>S: relayed
    S->>Sig: signal: SDP answer + ICE candidates
    Sig->>R: relayed
    Note over S,R: ICE finds a path, DTLS handshake, data channel opens
    R->>S: hello (encrypted, AES-256-GCM)
    S->>R: hello, meta + manifest (encrypted)
    R->>R: check fileId == link id= and hashes add up to fileId
```

**2. Moving chunks.** Every chunk is pulled, verified and re-shared, so peers download from each other, not just the sender.

```mermaid
flowchart LR
    A[Pick chunks:<br/>rarest first among<br/>neighbours] --> B[request to a<br/>neighbour that has them]
    B --> C[Neighbour reads chunk,<br/>encrypts AES-256-GCM,<br/>sends with backpressure]
    C --> D{Decrypt OK and<br/>SHA-256 matches<br/>manifest?}
    D -- yes --> E[Write at offset<br/>in .part file]
    E --> F[Save bitfield<br/>every 1 s<br/>for resume]
    E --> G[Announce 'have'<br/>to neighbours]
    G --> H[Neighbours can now<br/>request it from us]
    D -- no --> I[Drop chunk, request again;<br/>3 bad chunks: block peer]
    I --> A
    E --> A
```

## Security model

**Who can see what:**

| Party | Can see | Cannot |
| --- | --- | --- |
| Signaling server (and whoever runs it) | Room ids, peer ids, peers' IP addresses (they're inside SDP/ICE), and timing | Get the key: it stays in the link's `#` fragment and is never sent. Read file names, sizes or contents: all of that travels inside encrypted data channels |
| Network eavesdropper (Wi-Fi, ISP) | That two IP addresses exchange encrypted UDP traffic, and how much | Read anything: DTLS encrypts the channel, and every frame is AES-256-GCM encrypted on top |
| TURN relay (if you add one) | The same as an eavesdropper | The same as an eavesdropper |
| A peer without the key | Nothing useful | Decrypt frames, or inject them: frames that fail authentication are dropped and the peer is ignored |
| A peer that has the link | Everything, because it was invited | Hand out a fake file list: the link's `id=` pins the fileId, a list for another file is ignored, and one whose hashes don't add up to it gets the peer blocked. Corrupt chunks: each is checked against the manifest's SHA-256, and 3 bad chunks get the peer blocked |

**Guarantees:**
- **Confidentiality** of file contents and metadata from the server and the network.
- **Integrity:** link `id=` → fileId (hash of all chunk hashes) → manifest → every chunk's SHA-256. A receiver can't be given a different or corrupted file without noticing.
- **"Zero-knowledge"** means the signaling server never has the key and can't decrypt anything. (It doesn't refer to zero-knowledge proofs.)

**Not protected (known limits):**
- **The link is a bearer secret.** Anyone who gets it can download, and there's no revocation. Share it privately.
- **IP addresses are visible** to the signaling server and to your peers. That's inherent to direct peer-to-peer connections.
- **One AES key per room.** If a link leaks later, recorded traffic could be decrypted at the AES layer. (DTLS underneath uses fresh per-connection keys, so an eavesdropper would also need to break DTLS.)
- **Availability.** A malicious signaling server can refuse to introduce peers, but it can't read or alter data.
- **Older links without `id=`** trust the first file list a peer sends; the CLI prints a warning for them.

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

## Performance

Measured with `tests/bench.sh` and the end-to-end tests. **Setup:** Intel Core i5-13500H (12 cores / 16 threads), 16 GB RAM, NVMe SSD, Windows 11, Release build (GCC 16, MSYS2 UCRT64), sender and receivers as separate processes on **localhost**.

| Metric | Result |
| --- | --- |
| Throughput, one sender → one receiver | **~9 MB/s** sustained (200 MB in 22.9 s); 7.3 MB/s median over 3 × 500 MB runs while the benchmark also sampled memory 5 times a second |
| Hashing the file (manifest) | 500 MB in **1.15 s** (~430 MB/s, once, before the link is printed) |
| Memory (peak RSS) | 500 MB transfer: sender **22 MB**, receiver **20 MB**; 600 MB to two receivers: **27 MB** max. Memory doesn't grow with file size |
| Swarm | 13 peers capped at 5 links each: 12/12 receivers byte-identical, many fed by other receivers. Sender killed partway: 4/4 receivers still finished (see [tests](#tests)) |

**Where the time goes.** During a transfer, each process uses about one CPU core. On this machine OpenSSL does AES-256-GCM at 2.4 GB/s and SHA-256 at 1 GB/s on 128 KB blocks, so our encryption and hashing account for well under 1% of that. The cost is in the WebRTC transport inside libdatachannel: SCTP and DTLS processing of ~1.2 KB UDP packets (roughly 7,500 per second at 9 MB/s). The pre-scaling version measured the same 9.0 MB/s, so the partial mesh and rarest-first add no measurable overhead.

**Not measured:** transfers between separate machines or over the internet, where network latency and bandwidth will dominate, and swarms beyond 13 peers.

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
p2pshare get "p2pshare://192.168.1.20:8000/<room>#key=<key>&id=<fileId>" --out ~/Downloads
```

| Option | Meaning |
| --- | --- |
| `send --server <ws-url>` | Signaling server (default `ws://127.0.0.1:8000`) |
| `send --resume <link>` | Sender restarted: same file (checked against the link's `id=`), same room and key, so peers continue |
| `get --out <dir>` | Download directory (default: current directory) |
| `get --exit-when-done` | Quit after the download instead of seeding |
| `--neighbours N` | Direct links to keep (default 8; accepts up to 1.5×) |
| `--ice <url>` | Extra STUN/TURN server, e.g. `turn:user:pass@host:3478` |

To resume an interrupted download, run the same `get` command again with the same `--out`.

## Tests

```bash
build/p2pshare-tests       # unit tests: FIPS 180-2 SHA-256 and NIST AES-256-GCM vectors, rarest-first, link id=,
                           # frames, bitfield, links, manifest, file-name sanitizing
bash tests/e2e.sh          # end-to-end with real processes and real WebRTC
bash tests/bench.sh 500 3  # throughput + memory benchmark (500 MB, 3 runs)
```

CI (GitHub Actions) builds on Linux (GCC) and Windows (MSYS2 UCRT64), runs the unit tests on both, and runs the full end-to-end suite on Linux.

`e2e.sh` results (200 MB file unless noted, Windows 11, localhost):

```text
PASS  unit tests (63 checks, 0 failed)
PASS  wrong key is rejected
PASS  link id= pins the file: a mismatching file list is ignored, nothing written
PASS  mesh: two peers byte-identical; third peer received from b44cb8 52.0 MB, sender 148.0 MB
PASS  receiver crash at 692 chunks -> 'Resuming: 721 of 1601'
PASS  sender crash at 663 chunks: receiver paused, then resumed (never below 663)
PASS  signaling server killed at 22%: reached 37% without it, then finished
PASS  partial mesh: 12/12 receivers byte-identical in a 13-peer swarm; max links per peer 5 (limit 5); 24 received from other receivers
PASS  rarest-first: sender killed after sending 162% of the file; 4/4 receivers still finished from each other
```

The partial-mesh test runs 13 processes with `--neighbours 3` (accepting at most 5 links) on a 30 MB file. The rarest-first test kills the sender once it has uploaded about 1.5x a 100 MB file (the check runs every 0.1 s, so it fired at 162%): the four receivers had each fetched different chunks, so together they held the whole file and finished without it.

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
- Tested on one machine and localhost only; across the internet it needs a signaling server with a public address.
- Peers behind strict NATs need a TURN server (`--ice turn:...`).
- No choking / tit-for-tat: peers that only download get served as well as those that upload.
- One link tops out around 9 MB/s on localhost, limited by the WebRTC transport's per-packet CPU cost (see [performance](#performance)).
- See the [security model](#security-model) for what is and isn't protected.

## License

[MIT](LICENSE) © 2026 Altamash Zahid.

Third-party libraries: [libdatachannel](https://github.com/paullouisageneau/libdatachannel) (MPL-2.0, fetched at build time), [OpenSSL](https://www.openssl.org/) (Apache-2.0), [nlohmann/json](https://github.com/nlohmann/json) (MIT).
