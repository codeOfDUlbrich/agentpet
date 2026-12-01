# AgentPet Device Protocol, v1

Date: 2026-11-30
Status: Draft (for discussion with the maintainers before a PR)

## 1. Summary

AgentPet can mirror its pet to **external devices** on the local network: a desk display, an e-ink badge, a
phone app, a Raspberry Pi screen. The app is the **host**; each display is a **device**. This document is the
contract between them. It does not depend on any particular hardware. The first reference device is an ESP32-S3
rotary display (Waveshare ESP32-S3-Knob-Touch-LCD-1.8), maintained in its own repository.

Goals:
- A device can be built without reading AgentPet's source code: this document plus the conformance kit is enough.
- Devices are thin. The host does the conversion work (sprites, stats, mood) and sends each device only what it
  says it can handle.
- Safe by default. A device on the network can *view*. Only a device the user has explicitly *paired* can
  *control* anything.
- Additive evolution. New fields and message types don't break old devices or old hosts.

Non-goals (v1): internet relay, multiple hosts per device, audio, a device-side pet editor.

## 2. Principles

1. **The host is the single source of truth.** The selected pet, the stats and the settings live in AgentPet.
   Devices show them, and paired devices may ask to change them. A device never keeps its own competing copy.
2. **Capability negotiation.** The device says in `hello` what it is and what it can do. The host adapts: sprite
   size, pixel format, which messages it sends.
3. **Unknown means ignore.** Unknown message types and unknown fields are ignored on both sides. A breaking change
   bumps the protocol version.
4. **Privacy.** No hook message text, tool arguments, session ids, file paths or other agent content ever goes on
   the wire.
   - **Project names and remote host labels** (e.g. a VPS name from remote event forwarding) are sent only when the
     user has turned on "Share project names".
   - **The device chat line is built from an allowlist, never by filtering:** it comes only from AgentPet's own line
     pools (mood, idle, celebrate, break, reactions) or the counts line ("2 agents working, 1 waiting"). It is
     never derived from session text, so no current or future bubble theme (e.g. one that shows `Running: <cmd>`)
     can leak through it.

## 3. Discovery and transport

- **Bonjour:** service type `_agentpet._tcp`, TXT record `proto=1`, `path=/device`, `hostId=<16 hex>`, `tlsPort=<port>` (§6),
  `pairing=0|1` (1 while the host is accepting new pairings, §6). Default port 47629.
  - The default instance name is "AgentPet", not the computer name. The user can change it in Settings.
- **Host identity:** `hostId` is 8 random bytes (16 lowercase hex characters), created once and kept in the
  Keychain. It stays the same across renames, IP changes and restarts.
  - It is a **locator, not proof**: anyone can copy it into a Bonjour record. Who a paired device is really talking
    to is established only by the pairing key (§6).
  - A paired device connects only to hosts advertising its stored `hostId`, and uses discovery just to find that
    host's current address. A host that advertises the right `hostId` but fails authentication is treated as
    unreachable, never as a new host.
  - **Reconnect order:** a paired device tries, in order:
    - the last address and port where TLS and `auth` succeeded;
    - then every resolved address of every instance advertising its stored `hostId`, each with that instance's
      `tlsPort` (default 47630).

    It backs off only after all of them have failed. A paired device never connects to the open port, except to
    pair again after the user chose to on the device.
  - An unpaired device with several hosts in view should let the user choose (showing the instance name). If it
    can't, it takes the first one and shows that host's name. Choosing a host creates no trust.
- **Two endpoints:**
  - **Open port** (default 47629): `ws://<host>:<port>/device`, plain WebSocket. It is used by unpaired viewers
    and for pairing, and never carries commands or messages that change trust.
  - **Paired port** (`tlsPort`, default 47630): `wss://<host>:<tlsPort>/device`, WebSocket over TLS 1.2 with the
    pairing key as a pre-shared key (§6). Paired devices connect only here.
  
  Text frames carry JSON objects (UTF-8), binary frames carry asset chunks (§8).
- **No `Origin` header.** The host refuses an upgrade that carries one (browser protection).
- **Plain HTTP:** on both ports, a request that isn't a WebSocket upgrade to `/device` gets HTTP 400 and the
  connection closes. The request line and headers are at most 8 KiB in total; a larger request is closed without
  an answer.
- **Limits (host):** they count every TCP connection from the moment it is accepted, including connections still in
  the TLS handshake, in the upgrade or before `hello`.
  - **Open port:** at most 4 connections in total (handshake, role `none`, viewers, pairing). A role-`none`
    connection that isn't pairing is closed 10 s after `welcome`.
  - **Paired port:** at most 4 connections that have not yet passed `auth` (TLS handshake, upgrade, `hello`,
    `auth`), and, separately, at most 8 that have. A connection moves to the second pool only after a valid `auth`.
  - **Per address:** at most 2 unauthenticated connections per IPv4 address or IPv6 /64, per port. Authenticated
    sessions don't count towards this limit.
  - **No eviction by strangers:** the host never closes or replaces an authenticated session because of another
    connection's `hello` or TLS handshake.
    - Two sessions for the same `deviceId`: the newer one replaces the older one only after its own `auth`
      succeeds.
    - A `hello` on the open port that names a paired `deviceId` is an ordinary unpaired peer. It never affects
      that device's paired session.
  - **Messages:** device→host text messages ≤ 4 KiB, ≤ 20/s; `request_asset` ≤ 2/s. These limits apply per
    connection, on both ports.
    - A larger message closes the connection.
    - A message over the rate is dropped and answered with `error rate_limited`. A device that stays over the rate
      for 5 s is disconnected.
  - **Host messages:** the host never sends a JSON text message larger than 16 KiB. A device may close the session
    on a larger one.
  - **Time:** on the open port a device must finish the upgrade and send `hello` within 5 s of connecting. On the
    paired port the TLS handshake, the upgrade, `hello` and `auth` must all be done within 5 s of connecting.
  - **Slow readers:** each device's send queue is bounded. Stale state messages are replaced by the newest one. A
    device that makes no read progress for 10 s is disconnected.
  - **Cleanup:** turning the bridge off closes every session and frees its resources.
- **Keep-alive:** WebSocket ping/pong. Devices should reconnect with backoff (1 s → 30 s) and re-run discovery.
- **Listener lifecycle (host):**
  - the bridge is off by default;
  - a failure to listen (e.g. port in use) is shown in Settings, not only logged, and is retried with backoff;
  - a restart (toggle, port change) binds again only after the previous listener has reported `cancelled`, because
    cancelling is asynchronous and binding at once can fail with "address in use".
- **Encryption:**
  - **Paired sessions** run over TLS 1.2 with a pre-shared key (§6): encrypted, integrity-protected in both
    directions and mutually authenticated, all by a standard protocol. Nothing inside carries its own MAC.
  - **The open port** is plain `ws://`. Anything sent there can be read and changed on the LAN, so it carries only
    the reduced viewer data set and the pairing exchange. Pairing protects itself through the commitment and the
    code comparison (§6).
  - **TLS 1.3 is not used in v1:** Apple's Network.framework does not support TLS 1.3 with an external PSK (tested
    2026-12-01). Moving to 1.3 later is a version bump (§8.2).
- **Who can view:** when the user turns the bridge on for the first time, AgentPet asks:
  "**Paired devices only** (recommended)" or "**Anyone on this network**". The answer can be changed later.
  - **Paired only:** an unpaired device gets only `welcome` (role `none`) and can do nothing but pair. It is closed
    10 s after `welcome` unless it starts pairing. Switching to this mode closes every viewer session at once.
  - **Anyone:** unpaired devices are viewers. The host builds every message for a viewer from this allowlist and
    nothing else (one serializer, checked by the conformance kit, §9):
    - `state`: `petId`, `mood`, `chatLine`, `activeCount`. No `agents[]`.
    - `pets`: `selectedId`, `total`, `offset`, `items[{id, name, level, stage, thumbHash, credit}]`; `assetHash`
      only if pet art is allowed (below).
    - `care` (also via `get_care`): `petId`, `level`, `stage`, `hunger`. Nothing else.
    - `settings`: as is (it holds no user data).
    - `reaction`: as is.
    - `welcome` and `error`: as is.
    - Assets: thumbnails, plus packs only if the user turned on "Send pet art to viewers".
  - **Project names** go only to paired devices, over TLS, and only with "Share project names" on.
  - **`welcome.host`** is the Bonjour instance name, which the network can see anyway.

## 4. Session

```
device → host   {"type":"hello", "proto":1, "deviceId":"…", "name":"Desk Knob", "caps":{…}}
host  → device  {"type":"welcome", "proto":1, "host":"AgentPet", "hostId":"…", "role":"none"|"viewer"}
                    (open port)
host  → device  {"type":"welcome", "proto":1, "host":"AgentPet", "hostId":"…", "role":"controller", "challenge":"…"}
                    (paired port)
device → host   {"type":"auth", "mac":"…"}   (paired port only, §6)
host  → device  pets, settings, care, state   (in this order; only the features the device asked for;
                    the reduced set from §3 for viewers)
…               later: each message again whenever it changes
```

- `deviceId`: stable for the device, at most 32 printable ASCII characters. It should be random, created at the
  first start and again on a factory reset, rather than a hardware address such as the MAC address.
- `name`: a human name for the device, at most 32 bytes UTF-8. It is shown to the user when pairing.
- **Version:** if the host can't speak the device's `proto`, it sends
  `{"type":"error","code":"proto_unsupported","supported":[1]}` and closes.
- **`role`:** `none` or `viewer` on the open port (§3 "Who can view"); `controller` on the paired port, in effect
  only once `auth` has succeeded (§6).
- **Once per connection:** the device sends `hello` exactly once, as its first message. `deviceId`, `caps` and the
  role are fixed for the session. A second `hello` gets `error bad_request` and the session closes.
- **Paired port:** `welcome` always carries `challenge` (32 random bytes, fresh per connection). The host sends
  nothing after `welcome` until one valid `auth` arrives, within the time limit in §3. It then sends the full set;
  its arrival tells the device that `auth` succeeded. A missing, invalid or second `auth`, or any other message
  before `auth`, closes the session.
- **Open port:** `welcome` never carries `challenge`. The host answers `auth` with `error not_paired` and closes.

### Errors

`{"type":"error","code":"…","message":"…"?,"ref":"…"?}`. The codes in v1 are `proto_unsupported`,
`bad_request`, `not_paired`, `unknown_pet`, `rate_limited` and `asset_unavailable`. An error never closes the
session unless it says so. Devices may show the code. `message` is for logs only: at most 128 bytes of printable
ASCII, and devices never display it.

## 5. Capabilities

```json
"caps": {
  "display":  {"w":360, "h":360, "shape":"round"},
  "features": ["state", "care", "pets", "assets", "control"],
  "assets":   {"formats":["rle565"], "sprite":192, "thumb":64, "maxPackBytes":2097152},
  "text":     {"charset":"ascii", "chatLineBytes":95, "lang":["en"]}
}
```

- **`features`:** the message families the device wants. A tiny display can ask for just `["state"]`. `control`
  means the device wants to send commands, which requires pairing.
- **`assets`:**
  - `formats` lists what the device can decode, preferred first. v1 defines `rle565` (§8).
  - `sprite` and `thumb` are the square canvas sizes in pixels; the host scales to them.
  - `maxPackBytes` is the largest pack the device accepts; the host thins frames to fit.
- **`text`:** limits for strings. The host cuts strings on whole characters to fit, and maps text to ASCII when
  `charset` is `ascii`.
  - **`charset`:** `ascii`, `latin1` or `utf8`.
  - **`lang`:** the languages the device can show, preferred first.
  - **Choosing a language:** the host writes its generated text (chat lines, reactions, counts lines) in the first
    language of `lang` that the app supports and the charset can show. Otherwise it uses English. A device with
    `charset: ascii` therefore never receives Vietnamese or Chinese lines that would turn to nothing.
  - **Names:** pet names are user data and are sent as they are, cut to fit.
- **Missing fields:** if `caps` or a field is missing, the host uses these defaults: features
  `["state","care","pets"]`, no assets, ascii text with 95-byte lines.
- **Caps are requests, not permissions.** The host enforces its own ranges. A value outside them gets
  `error bad_request` and the session closes:

  | Field | Range |
  |---|---|
  | `display.w`, `display.h` | 16–1024 |
  | `assets.sprite` | 16–512 |
  | `assets.thumb` | 16–256 |
  | `assets.maxPackBytes` | 1 KiB–8 MiB |
  | `text.chatLineBytes` | 16–512 |
  | `features`, `formats`, `lang` | ≤ 16 entries of ≤ 16 bytes each |
  | unknown `charset` | treated as `ascii` |

  **Conversion:** the host converts at most one asset at a time across all devices, caches the result by (pet,
  canvas size, format), queues at most 1 conversion per device, and cancels a queued conversion when its request is
  replaced.
  - The conversion cache is bounded (least recently used out first, e.g. 64 MiB).
  - Requests from paired sessions run before requests from viewers.
  - The host may answer `asset_unavailable` to a viewer that asks for a canvas size it hasn't converted yet.

## 6. Roles and pairing

| | none ("Paired devices only") | viewer ("Anyone on this network") | controller (paired) |
|---|---|---|---|
| Receives state, care, pets, settings, assets | no | reduced set only (§3) | yes, full set |
| Browses any pet's stats and assets (`get_care`, `get_pets`, `request_asset`) | no | yes, reduced set (§3) | yes |
| Changes anything (`select_pet`, `set_setting`, `pet_tap`, …) | no | no → `error not_paired` | yes |
| May start pairing (`pair_request`) | yes | yes | — |

**Pairing mode.** The host accepts `pair_request` only while the user has "Pair new device" open in AgentPet's
settings (TXT `pairing=1`), for at most 2 minutes:
- one pairing at a time;
- at most 3 attempts per window in total (not per IP);
- if a second `pair_request` arrives while one is pending, the host aborts **both**, sends `error not_paired` to
  both, and shows "Another device tried to pair at the same time. Try again.";
- outside the window the answer is `error not_paired` with no prompt on the Mac;
- the window limits when an attempt may start. An attempt already running when the window closes may finish
  within its own 60 s.

A device on the network can always prevent pairing by sending `pair_request` during the window. This is inherent to
numeric comparison and doesn't let it pair. The Mac shows the IP address of the interfering request.

**Pairing** is numeric comparison following the Bluetooth LE Secure Connections pattern: ephemeral keys, a
commitment before the nonces are revealed, a code over the whole transcript, confirmation **on both devices**, then
key confirmation. A device needs a screen that can show 6 digits and at least one input (a button, a tap or a knob
press) to confirm. Devices without an input can't pair; they stay viewers. Pairing runs on the open port, after
`hello` and `welcome`.

1. **Device asks:**
   `{"type":"pair_request","deviceId":"…","name":"…","pub":PK_D}`, where `PK_D` is a fresh ephemeral X25519
   public key. `deviceId` must equal this connection's `hello.deviceId`; otherwise the host answers
   `error bad_request` and the attempt aborts.
2. **Host commits:** `{"type":"pair_commit","pub":PK_H,"commit":C}`.
   - `PK_H` is a fresh ephemeral X25519 key for this attempt, never the host's long-term identity.
   - `N_H` is 16 random bytes.
   - `C = HMAC-SHA256(key=N_H, "agentpet-pair-commit-v1" ‖ PK_H ‖ PK_D)`.
3. **Device answers with its nonce:** `{"type":"pair_nonce","nonce":N_D}`, where `N_D` is 16 random bytes. The
   device sends this only after it has received `C`.
4. **Host reveals:** `{"type":"pair_reveal","nonce":N_H}`. The device recomputes `C`; a mismatch aborts.
5. **Both compute:**
   - `S = X25519(own_priv, peer_pub)`. An all-zero `S` (low-order point) aborts.
   - The transcript `T` is the length-prefixed concatenation (each field `u16be(len) ‖ bytes`) of these fields, in
     this order:

     | Field | Bytes |
     |---|---|
     | label | ASCII `agentpet-pair-v1` |
     | protocol version | one byte, `0x01` |
     | `hostId` | the 8 raw bytes, not the hex text |
     | `deviceId` | its ASCII bytes, as sent in `pair_request` |
     | `hostName` | the UTF-8 bytes of `welcome.host` on this connection, exactly as sent |
     | `deviceName` | the UTF-8 bytes of `pair_request.name`, exactly as sent (the Mac shows a cleaned copy) |
     | `PK_D`, `PK_H`, `N_D`, `N_H` | raw bytes |

   - `SAS = u32be(HKDF-SHA256(IKM=S, salt=SHA-256(T), info="agentpet-pair-sas-v1", L=4)) mod 1 000 000`, shown as
     6 digits with leading zeros.
   - `K = HKDF-SHA256(IKM=S, salt=SHA-256(T), info="agentpet-pair-key-v1", L=32)`.
   - K is only ever used as the input to HKDF. Its subkeys, each `HKDF-SHA256(IKM=K, salt="", info=…, L=32)`:
     - `K_conf` with `info="agentpet-pair-confirm-key-v1"`, for the key confirmation (step 7);
     - `K_auth` with `info="agentpet-auth-key-v1"`, for `auth`;
     - the TLS PSK and its identity (below).
6. **The user confirms on both devices:**
   - The Mac shows "Pair 'Desk Knob' (…a95f4, 192.168.178.184)? Code 482 913. Allow only if the same code is on the
     device's screen." The name is cleaned first: control characters and bidi overrides are removed.
   - The device shows the same code and asks for confirmation (e.g. press the knob).
   - If the `deviceId` is already paired, the dialog says "replaces the existing pairing".
   - If the user denies on the device, the device sends `{"type":"pair_abort"}` and aborts.
7. **Key confirmation:**
   - After the user confirms on the device, it sends `{"type":"pair_confirm","mac":HMAC-SHA256(K_conf,"agentpet-dev-confirm-v1" ‖ T)}`.
   - After Allow, and once the device's confirmation is valid, the host sends
     `{"type":"pair_ok","hostId":"…","mac":HMAC-SHA256(K_conf,"agentpet-host-confirm-v1" ‖ T)}`.
   - **Device:** it checks that MAC, and that `pair_ok.hostId` equals the `hostId` in T; otherwise it aborts. Then
     it stores the `hostId` from T, the host name and K. It closes the open-port connection and connects to the
     paired port.
   - **Host:** it stores `deviceId` + name + K as a **pending** pairing and restarts the paired listener with it.
     - The pairing becomes final at the device's first successful `auth` on the paired port. Only then does it
       replace an earlier pairing for the same `deviceId`.
     - A pending pairing with no `auth` within 2 minutes is removed, and the Mac shows "Pairing did not complete."
   - **Deny on either side, any mismatch, an invalid key or a timeout:** abort. The host sends `error not_paired`,
     or the device sends `pair_abort`, whichever side aborts. A new attempt uses fresh keys and nonces.
   - **Timeout:** 60 s per attempt, including the user's confirmation. It runs from the moment the host receives
     `pair_request` (on the device, from sending it).

**Pairing state machine.** A pairing attempt is bound to the one connection that sent `pair_request`. Messages from
any other connection never affect it.
- Each side accepts the messages of an attempt exactly once and only in this order: `pair_request` →
  `pair_commit` → `pair_nonce` → `pair_reveal` → `pair_confirm` → `pair_ok`.
- The device sends at most one `pair_nonce` per attempt, and only after exactly one `pair_commit`. The host sends
  `pair_reveal` only after exactly one `pair_nonce`.
- Neither side ever recomputes or redisplays a code within an attempt.
- Any repeated, missing or out-of-order pairing message, a message from another connection, or `hello`, `auth` or
  a command during the attempt aborts the attempt as in step 7 and counts against the attempts in the window.
- `pair_abort` from the device or `error not_paired` from the host may arrive at any point and ends the attempt.

An attacker in the middle has to commit to its key before it learns the other side's nonce. It therefore matches
the code with probability 10⁻⁶ per attempt, and each attempt shows the user a dialog.

**Encoding:** binary values (`pub`, `commit`, `nonce`, `mac`, `challenge`) are standard Base64 with padding
(RFC 4648 §4), decoded strictly. Keys are 32 bytes, nonces 16, MACs 32, `challenge` 32; any other length aborts.
MACs and hashes are always computed over the raw bytes, never over the Base64 text. All commitment, MAC and
all-zero checks are constant-time. After pairing succeeds or aborts, both sides erase the ephemeral private keys,
`S`, both nonces and the SAS. On abort they also erase any K or subkey already derived.

**Every later connection** goes to the paired port:

1. **TLS:** TLS 1.2 with an external PSK.
   - **TLS 1.2 exactly.** Both sides refuse TLS 1.1 and older, and TLS 1.3 (§3).
   - `PSK = HKDF-SHA256(IKM=K, salt="", info="agentpet-tls-psk-v1", L=32)`.
   - **PSK identity** = the 16 lowercase hex characters of `HKDF-SHA256(IKM=K, salt="", info="agentpet-tls-id-v1",
     L=8)`. It is opaque and differs per pairing, so the cleartext handshake doesn't reveal the `deviceId`. The
     host derives it from each stored K when it builds the listener's key set; the device derives it from its own K.
   - Cipher suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (0xCCAC), which has forward secrecy. Both sides
     MUST support it and MUST NOT offer or accept any other suite in v1, in particular none without forward secrecy
     such as `TLS_PSK_WITH_AES_128_GCM_SHA256` (0x00A8).
   - No renegotiation; compression off.
   
   A completed handshake proves to the device that the host holds K, and to the host that the device holds the
   key for *some* paired identity. The host can't learn which one.
2. **WebSocket upgrade** and `hello` as in §4.
3. **Device identification inside TLS:**
   - the host's `welcome` carries `hostId` and a fresh 32-byte `challenge`;
   - **the device checks** that `welcome.hostId` is the one it stored; otherwise it closes without answering;
   - the device answers `{"type":"auth","mac":HMAC-SHA256(K_auth,"agentpet-auth-v1" ‖ deviceId ‖ challenge)}`, with
     the label and `deviceId` as ASCII bytes and `challenge` as its 32 raw bytes;
   - the host checks it with the K stored for the `deviceId` from `hello`, never with "any key that verifies". An
     unknown `deviceId` or a mismatch closes the session.
   
   This step is needed because Network.framework doesn't tell the server which PSK identity was used.
4. **Controller:** once the host has sent the full set, the role is `controller`.

**Listener and keys (host):** the TLS listener's key set is fixed when it starts. When a pairing is added (pending,
step 7) or removed, the host restarts the paired listener, following the listener lifecycle in §3.
- **Restarts** are serialized and coalesced. The key set is read from the Keychain when the new listener binds,
  after the old one reported `cancelled`, never when the restart was requested.
- **Removed pairing:** cancelling a listener does not close the connections it already accepted. The host therefore
  closes every session of a removed pairing itself, before the restart.
- **Other devices:** whether their sessions survive the restart is implementation-defined (§11, open question 7).
  Devices must handle both cases. A device that loses its session reconnects as in §3.

A paired device that can't complete TLS or the checks above shows "not connected" and applies no data to its
paired view. It doesn't connect to the open port meanwhile (§3).

**Removed on the Mac while the device was offline:** the device's TLS handshakes then fail, which looks the same as
an attack. After its reconnects have failed for at least 10 minutes, the device may show "Can't reach host. Pair
again?". It deletes K only when the user confirms, and never starts pairing on its own.

**Unpairing:** either side can end a pairing.
- **`unpaired`** (host → device, no fields, paired port only): the host has deleted this pairing. The device deletes
  K and the stored `hostId` and shows that it is no longer paired. The host closes the session after sending it.
- **From the Mac:** the user removes the device in AgentPet's settings. The host **atomically revokes the pairing
  and every live session using it**: their keys, pending operations and queued commands. It sends `unpaired` to a
  connected session before closing it. Before carrying out any command, the host checks again that the pairing is
  still valid.
- **From the device:** the device sends `unpair` over its TLS session. The host deletes its entry, answers
  `unpaired`, closes the session and restarts the paired listener. The device deletes K when `unpaired` arrives.
- **From the device, host unreachable:** if the host doesn't answer within 5 s, or can't be reached at all, the
  device may offer "Forget host anyway". It then deletes K and the stored `hostId`, and tells the user to remove the
  device in AgentPet's settings too. The host's entry stays until then; it grants nothing without K.
- **Trust messages:** a device acts on `unpaired` and other messages that change trust only when they arrive over
  its TLS session, never from the open port.
- **What gets deleted:** on unpairing or a factory reset, the device deletes K and the stored `hostId`. On a
  factory reset it also deletes all cached assets (§8.1).
- **A lost or compromised device** must be removed on the Mac. Resetting the device doesn't revoke a copy of K
  someone made earlier.
- **Device list (host):** AgentPet's settings list every pairing with the device name, the end of its `deviceId`,
  when it last authenticated and from which IP address. "Remove all devices" deletes every pairing and creates a
  new `hostId`.

**Storing keys:**
- **Host:** `hostId` and the pairing keys K are kept in the macOS Keychain with
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced through iCloud. They never appear in files,
  logs, crash reports, process arguments or `defaults`. If the Keychain entries are lost, every device has to be
  paired again.
- **Device:** K is the device's only secret. Anyone who can read the device's storage can act as that device until
  it is unpaired.
  - Devices should keep K in encrypted storage where the platform offers it: on phones, the Keychain or Keystore;
    on ESP32, the profile below.
  - **ESP32 hardening profile (SHOULD, for devices given to users):**
    - flash encryption in **Release** mode (in Development mode, anyone with USB access can still flash and read
      back plaintext);
    - Secure Boot v2;
    - NVS encryption, with its key derived from an HMAC key in eFuse where the chip has the HMAC peripheral
      (e.g. ESP32-S3);
    - JTAG disabled in eFuse, and the UART download mode disabled or set to secure download mode.
    
    These eFuse settings are permanent: a board set up this way can no longer be flashed freely over USB.
  - **Development devices** usually run without this profile, or with flash encryption in Development mode. Anyone
    with a minute of USB access can then read K. That is acceptable on a developer's desk, but such a device does
    not have encrypted key storage.
  - Devices without encrypted storage must say so in their documentation, so users know to unpair a lost device.
  - K is never shown, logged or exported.

### 6.1 Session security

- **Changes only over TLS:** commands (`select_pet`, `set_setting`, `pet_tap`, `unpair`, and later
  `approval_decision`) are accepted **only** on a paired TLS session, after `auth` (step 3 above). On the open port
  they get `error not_paired`.
- **No extra MACs:** apart from `auth` and the pairing exchange, messages carry no signatures, counters or MACs of
  their own. TLS provides integrity, replay protection and ordering for the whole session, in both directions,
  including asset chunks and `unpaired`.
- **Re-checking:** before carrying out a command, the host checks again that the pairing still exists.
- **Approvals** (§11) are not part of v1. TLS alone doesn't unblock them; they also need their own per-device
  permission.

## 7. Messages

### Host → device

| type | fields |
|---|---|
| `state` | `petId`, `mood` (`idle`,`working`,`waiting`,`done`,`celebrate`,`sleepy`,`levelup`), `chatLine`, `activeCount`, `agents[{kind,state,project}]` (≤ 8, controllers only; `project` is "" unless shared) |
| `care` | `petId`, `level`, `xp`, `xpNext`, `stage`, `hunger` (0–100), `streak`, `tokensToday`, `days[14]` (oldest → newest), `achievements[]` |
| `pets` | `selectedId`, `total`, `offset`, `items[{id, name, level, stage, assetHash?, thumbHash?, credit?}]` (`credit`: §8.1) |
| `settings` | `animationsEnabled`, `animationSpeed` (1–30 frames per second of sprite playback), `showChat`, `soundMuted` |
| `reaction` | `petId`, `kind` (`pet` in v1), `tier` (0–2), `line`, `effects[]` (`squash`, `hearts`), `durationMs`, `seq`; see §7.1 |
| `welcome`, `error` | see §4; both ports |
| `pair_commit`, `pair_reveal`, `pair_ok` | see §6; open port only, within a pairing attempt |
| `unpaired` | no fields; paired port only (§6 "Unpairing") |
| binary | asset chunks, §8 |

The table lists the full set a controller gets. **Viewers** get only the fields in the allowlist in §3.

- **Pet ids:** each id is a stable *device id* per pet: `"p"` + 16 hex digits of FNV-1a 64 over the host's internal
  id. These ids are 17 bytes and say nothing about the user's files.
- **`care`:** sent unprompted for the selected pet, and on request (`get_care`) for any other one.
- **Value sets:**

  | Field | Values |
  |---|---|
  | `agents[].kind` | `claude`, `codex`, `gemini`, `cursor`, `opencode`, `windsurf`, `antigravity`, `copilot`, `kiroCLI`, `droid`, `pi`, `grok`, `jcode`, `cli`, `unknown` |
  | `agents[].state` | `working`, `waiting`, `idle` |
  | `stage` | `Hatchling`, `Companion`, `Scout`, `Hero`, `Legend` |
  | `hunger` | 0 full, 25 satisfied, 50 peckish, 75 hungry, 100 starving (steps of 25 in v1) |
  | `achievements[]` | AgentPet's internal achievement ids |

  `stage` and the achievement ids are stable identifiers, not display text; devices may localise them.
- **Time:** `tokensToday`, `days[]` and `streak` are counted in the host's local time zone, by calendar day.
  `days[13]` is today.
- **Unknown values:** a device treats an unknown `mood` as `idle`, an unknown `agents[].state` as `idle`, an
  unknown `kind` as `unknown` and an unknown `stage` as text. It skips unknown `effects` and unknown achievement
  ids. A host treats an unknown setting key or value as `error bad_request`.
- **Device clamps:** a device clamps `settings.animationSpeed` to 1–30 and `reaction.durationMs` to 0–10 000 ms,
  whatever the host sends.
- **Long pet lists:** `pets.items` holds at most 24 entries: the selected pet first, then by last use. `pets` has
  `total` (all installed pets). A device that wants to browse more sends `get_pets {offset, limit ≤ 24}` and gets a
  `pets` message with `offset` set. Unprompted `pets` messages always start at offset 0.
- **`settings.animationSpeed`:** how fast sprite frames advance. Hosts cap idle and sleepy playback at 2 fps;
  devices should do the same. (P1/P2 drafts called this field `animationFPS`; hosts send both names during v1.)

### Device → host

"Role" is the lowest role that may send the message.

| type | fields | role | port |
|---|---|---|---|
| `hello` | see §4; exactly once, as the first message | — | both |
| `pair_request` | `deviceId`, `name`, `pub`; see §6 | none | open |
| `pair_nonce`, `pair_confirm`, `pair_abort` | see §6; only within a pairing attempt | none | open |
| `auth` | `mac`; see §6 | — | paired |
| `get_care` | `id` | viewer | both |
| `get_pets` | `offset`, `limit` (≤ 24) | viewer | both |
| `request_asset` | `kind` (`pack`/`thumb`), `id`, `hash` ("" = the current version) | viewer | both |
| `select_pet` | `id` | controller | paired |
| `set_setting` | `key`, `value` (see below) | controller | paired |
| `pet_tap` | — (see §7.1; viewers react locally instead) | controller | paired |
| `unpair` | — (§6 "Unpairing") | controller | paired |

**Settings a controller may change** (`set_setting`; anything else → `error bad_request`):

| key | type | range | effect in AgentPet |
|---|---|---|---|
| `animationsEnabled` | bool | | the pet animates |
| `animationSpeed` | int | 1–30 | sprite playback speed |
| `showChat` | bool | | chat bubbles on |
| `soundMuted` | bool | | both event sounds off/on |

**Value types:** a bool is JSON `true` or `false` only. An int is a JSON number without fraction or exponent,
inside its range. Anything else (a string, `1` for a bool, `5.0` for an int) gets `error bad_request`.

Hook installation, project sharing, the bridge itself and anything account-related can never be changed from a
device.

### 7.1 Petting (tap reactions)

In AgentPet, clicking the pet:
- squashes it (1.12 × 0.82, anchored at the bottom, spring back);
- shows hearts and a reaction line for 2 s, and plays a sound.

The line comes from a tier set by how many taps landed within 3 s of each other: 1–2 → tier 0, 3–5 → tier 1,
6+ → tier 2. There is a 0.4 s cooldown. The protocol mirrors this in both directions:

- **Tap on the host** (the desktop pet): the host sends `reaction` to every device that wants `state`.
- **Tap on a controller device:** the device sends `pet_tap`. The host runs exactly the same logic (cooldown,
  tiers, line, sound on the Mac) and sends the resulting `reaction` to every device, including the one that was
  tapped. The host owns the tier count, so taps from several devices and the Mac add up.
- **Tap on a viewer device:** a viewer can't change the host, but petting should still feel alive. It plays the
  reaction locally with the same rules (its own tier counter, its own lines), and sends nothing.
- **Playing a `reaction`:**
  - devices play the listed `effects` they support and skip the rest;
  - they show `line` for `durationMs`, replacing the chat line meanwhile;
  - devices with an ascii `text.charset` get a line with the emoji removed;
  - `tier` lets a device pick its own lines or effects instead;
  - `seq` increases per reaction, so a device drops a repeated or late one.
- **Effect names in v1:**
  - `squash`: a short squash-and-spring of the sprite, anchored at the bottom;
  - `hearts`: hearts rising from the pet.
  
  Future effects (e.g. `jump`, `spin`) are added by name. A host must not rely on a device supporting any effect.

**Selecting a pet:** `select_pet` changes AgentPet's selected pet, the same as picking it in the app. Every device
then follows through `pets` and `state`. A viewer device that wants a pet browser shows other pets with `get_care`
and `request_asset`, but its main pet view always shows the host's selection.

## 8. Assets

The `rle565` format and the transfer below are the v1 asset format.

- **Canvas:** sizes come from `caps.assets` (`sprite`, `thumb`). The host keeps the aspect ratio, uses
  nearest-neighbour when enlarging and high quality when shrinking, centres horizontally and aligns to the bottom.
  Alpha < 128 is transparent.
- **Byte order:** every multi-byte integer in RLE run headers, `APK1`, `APT1` and the chunk header is
  little-endian. Only the RGB565 pixels are big-endian.
- **RLE565 runs** (u16 little-endian header):
  - bit 15 set: a transparent run of `hdr & 0x7FFF` pixels;
  - otherwise: `hdr` literal pixels follow, RGB565 big-endian.
  
  Runs may cross rows and sum to exactly w×h.
- **Pack blob `APK1`:**
  - Header: magic `APK1`, u16 w, u16 h, u8 nclips = 7, u8 reserved, u16 nframes.
  - Clip table, 7 × {u8 fps, u8 first, u8 count, u8 reserved}, in mood order idle, working, waiting, done,
    celebrate, sleepy, levelup.
  - Frame table, nframes × {u32 offset, u32 length}, then the frame data.
  - Moods may share frames. ≤ 64 frames, ≤ `maxPackBytes`.
  - **Clip fps:** hosts write a fixed default (8, or 2 for idle and sleepy). Playback speed comes from
    `settings.animationSpeed`, so devices may ignore the value. A value outside 1–30 makes the blob invalid.
- **Thumbnail blob `APT1`:** magic, u16 w, u16 h, one RLE565 frame (the first idle frame).
- **Hashes:** 16 lowercase hex digits of FNV-1a 64 over the blob. `pets.items[]` carry them once the host has
  converted that pet; a missing hash means "not converted yet", not "gone". Devices keep their cached copy until
  a different non-empty hash arrives.
- **Requesting:** `request_asset` with `hash:""` asks for the current version of any pet. The host converts it on
  demand if needed. Devices should keep at most 4 requests in flight and retry with backoff (5 s → 60 s).
- **Chunks:** binary frames ≤ 8 KiB:
  - `"AP"`, u8 version 1, u8 kind (1 pack, 2 thumb), u32 total, u32 offset, char[16] hash, u8 id_len (≤ 23), id,
    payload;
  - in order, one transfer per device at a time;
  - JSON messages go first between chunks;
  - a new pack request replaces a running pack transfer.
- **Device side:** treat all host data as untrusted. These checks are required, **before every allocation, copy
  or write**, not only before the finished blob is used:
  - **Chunk header:** complete (29 bytes + `id_len`); version 1; kind 1 or 2; `id_len` 1–23 with printable ASCII;
    the hash is 16 lowercase hex characters.
  - **Transfer:**
    - offset 0 only for a (kind, id, hash) the device requested;
    - `total` ≤ the device's own limit for that kind (not only the host's word);
    - `offset == bytes received so far`;
    - `payload_len ≤ total − offset` (compared by subtraction, never by addition);
    - `total`, kind, id and hash must not change during a transfer.
  - **Blob:** check the magic and the hash, then the whole layout:
    - w and h equal to the requested canvas;
    - `nclips == 7`, `1 ≤ nframes ≤ 64`;
    - each clip `fps` 1–30, `count ≥ 1` and `first + count ≤ nframes`;
    - every frame `offset ≥ end of the tables` and `length ≤ blob size − offset`.
    
    Frames may overlap or be shared. Trailing bytes after the last frame are allowed.
  - **RLE:**
    - a run of 0 is invalid;
    - every run must fit into the pixels still missing;
    - literal data must be present in full;
    - a frame decodes to exactly w×h pixels and uses exactly its `length` bytes.
  - **Files:** cache file names come only from validated hashes, never from ids or names.
  - **Cache bound:** a device bounds its asset cache (a byte or entry limit of its choice) and evicts the least
    recently used entries first. A full cache never stops it from storing keys or settings.
  - **After pairing:** a device that becomes paired discards the assets it cached as a viewer. They came over
    `ws://` and may have been changed on the way.
  - A pack becomes active only after all checks have passed. FNV hashes identify the cache entry; they say nothing
    about where the data came from.

### 8.1 Pet art and rights

AgentPet bundles no pet art. Each pack is installed by the user at runtime and belongs to its creator under the
creator's own terms. The device protocol keeps it that way:

- **Personal display only.** The host converts only packs the user installed, locally, and sends them only to
  devices the user connected on their own network. The conversion changes the format, not the art. Devices cache
  assets only to display them.
- **No pet art in device projects.** Firmware, apps, test fixtures, the conformance kit and its golden blobs must
  not contain pet assets from the catalog. Use procedurally generated or self-made art.
- **No preloaded caches.** A device must not be distributed with cached pet assets. A device should offer a way to
  clear its cache (and must clear it on factory reset).
- **Attribution travels with the pet.** `pets.items[]` may carry `credit` (e.g. the submitter's name and the
  source). Devices that show pet details should show it.

### 8.2 Versioning and deprecation

- **Additive changes stay at `proto: 1`:** new message types, new optional fields, new enum values (with the
  fallbacks in §7), new `features`, new asset formats. Their rules are defined in §2 (principle 3) and §7.
- **Breaking changes go to `proto: 2`:** a field changing meaning or type, a required field removed, a different
  pairing or key scheme. A host supports the previous major version for at least one AgentPet minor release
  after the new one ships, and says so in `error proto_unsupported.supported`.
- **Renamed fields:** the host sends both the old and the new name for at least two AgentPet minor releases. The
  spec marks the old one as deprecated. Devices read the new name when both are present. Today this applies to
  `settings.animationFPS` → `animationSpeed`.
- **This document records its own changes:** a "Changes" list at the end, one line per change with the AgentPet
  version that ships it.

## 9. Conformance kit

`tools/device-kit/` in the AgentPet repository (planned):
- `fake_host.py`: a host with procedurally generated pets (no pet art), for people building devices;
- `fake_device.py`: a device that checks every message against the JSON schemas, for host development. It also
  checks that a viewer receives nothing outside the allowlist in §3, and that `auth` on the open port is refused;
- `schemas/*.json`: JSON Schema for every message;
- `golden/`: reference blobs with expected hashes and decoded PNGs;
- `golden/malformed/`: blobs and chunk sequences a device must reject without crashing, each labelled with the
  check in §8 it breaks: bad magic or hash, frames or clips out of range, clip `fps` 0, a run of 0, a run that
  overflows the frame, truncated literals, a truncated chunk header, a wrong `offset`, `total` changing mid-transfer;
- `golden/pairing.json`: one complete pairing with every input and T, C, the SAS, K, `K_conf`, `K_auth`, both
  confirmation MACs, the PSK, the PSK identity and one `auth` MAC;
- TLS checks: both sides refuse a peer that offers only `0x00A8`, and a peer that offers anything but TLS 1.2.

A device is conformant if `fake_device`'s checks pass against it in the role it claims, it renders the golden blobs
pixel-exact, and it rejects every malformed one.

## 10. Reference devices

| Device | Repository | Features |
|---|---|---|
| Waveshare ESP32-S3-Knob-Touch-LCD-1.8 (360×360 round, rotary + touch) | desk-pet | state, care, pets, assets, control |

## 11. Planned extensions (v1.x) and open questions

### Planned extensions

None of these break v1: each is a new message type or field that old devices ignore, enabled through `features`.

1. **Tool-call approvals** (`features: "approvals"`, controller only). Not part of v1. TLS (§6.1) protects the
   transport, but that isn't enough: someone who read K from a device's flash could approve code execution on the
   Mac. Before approvals ship, all of these hold:
   - Approval rights are a separate per-device permission, off by default, granted on the Mac after pairing, and
     offered only to devices whose documentation declares encrypted key storage (§6 "Storing keys").
   - The summary is built from an allowlist (a tool name from a fixed set plus a fixed-template phrase), never
     derived from tool arguments, and never contains file paths or file contents, whatever the project-sharing
     setting (§2 principle 4).
   - `approval_decision` echoes the SHA-256 of the exact `approval` message it answers. The host rejects a mismatch,
     or a `requestId` that is no longer pending.
   - Removing approval rights or the pairing takes effect before any pending decision is carried out.

   Messages:
   - **Host to device:** `approval` with `{requestId, sessionAgent, tool, summary}`. A later `approval_resolved`
     with `{requestId}` comes when the request was answered anywhere.
   - **Device to host:** `approval_decision {requestId, decision: "allow"|"deny", approvalHash}`. This maps to
     AgentPet's existing `resolveApproval`.
   - Fits devices with a physical control, e.g. pressing the knob to allow and holding to deny.
2. **Split mode: one pet per project.** `state` becomes per window:
   `windows[{key, petId, mood, chatLine, activeCount, projectLabel?}]`. The old single `state` is kept for the main
   pet, so old devices keep working. Devices that want this set `features: "windows"`.
3. **Events.** `event {kind, petId, line?, durationMs}` lets devices show a moment instead of inferring it from
   `mood`. Kinds:
   - `achievement` (with `achievementId`);
   - `levelup` (with `level`);
   - `break_start` / `break_end` (break reminder);
   - `meal` (a finished session fed the pet).
4. **Mood-specific sound cues.** Devices with a speaker could play short cues when `soundMuted` is false. The cue
   set has to be defined first, without bundling AgentPet's sound assets.
5. **More asset formats:**
   - `png` for capable devices (phones, Linux);
   - `mono1` / `gray4` for e-ink, with a dithering rule;
   - a `refreshHintMs` cap in `caps.display` so the host can send fewer state updates to slow displays.

### Open questions for the maintainers

1. Is a device bridge in scope for AgentPet, off by default, with no impact unless the user turns it on?
2. Where should this protocol and the conformance kit live: in this repo or in a separate one?
3. Pairing UI: a sheet in Settings or a notification?
4. Windows/Linux (Tauri) parity: is a port wanted later? v1 is macOS only.
5. **Relation to remote event forwarding (PR #93, roadmap issue #18).**
   - **Two directions:** #93 brings agent events *into* AgentPet from remote machines (loopback HTTP, a token).
     This protocol sends the pet *out* to displays (LAN WebSocket, pairing). They differ in direction and trust
     model, so they stay separate endpoints.
   - **Shared code:** they could share one listener helper with bounded reads, timeouts, failure state and
     restart-after-cancel, so the same bugs aren't fixed twice.
   - **Shared settings:** a single "Connections" section in Settings, with "Remote servers" (incoming) and
     "Desk devices" (outgoing), instead of two separate cards in the General tab.
   - **Privacy:** remote host labels from #93 follow §2 principle 4.
6. **Splitting the work:** would you prefer three PRs? (1) protocol + read-only server, (2) assets, (3) pairing and
   commands.
7. **Not yet tested on real hardware.** Each of these changes wording in §6, and must be settled before this spec
   is called normative:
   - that ESP-IDF's mbedTLS completes a `0xCCAC` handshake with Network.framework (so far only compiled);
   - whether connections the paired listener already accepted survive its restart;
   - that Network.framework's listener, configured with `0xCCAC` alone, refuses a client that offers only `0x00A8`.
8. **`hostId` in the TXT record** lets anyone who sees the Mac on two networks link the two. Leaving it out would
   make paired devices try every instance; rotating it would unpair every device. Is the trade worth it?

## Changes

- 2026-12-01: follow-up security review (desk-pet docs/reviews/security-review-followup.md). Pairing: state machine, `pair_abort`, both names in T and every T/MAC encoding pinned, pending pairing until the first `auth`, subkeys `K_conf`/`K_auth`, constant-time checks, erasure on success, 60 s timeout defined. Sessions: stale message tables fixed (`auth` paired port only and refused on the open port, nothing sent before `auth`, `unpaired` defined), separate connection pools per port, role-`none` closed after 10 s, reconnect order, listener restart rules, TLS 1.2 and 0xCCAC stated as MUST. PSK identity is now an opaque value derived from K instead of `deviceId`: the host derives it from each stored K when it builds the listener, so the key set stays fixed per listener and the host still needs no identity from the handshake; `auth` still identifies the device. Viewer allowlist (no `agents[]`), approvals need a per-device permission and encrypted key storage, no paths ever. Byte order, JSON size limits, clamps, clip fps, cache bounds, ESP32 hardening profile, device list, device-side unpair, `set_setting` types, `error.message` cap, malformed golden blobs; untested points listed in §11.
- 2026-11-30: pairing reworked to the BLE-SC pattern after three security reviews (desk-pet docs/reviews); caps limits, slots, viewer data set, asset bounds checks, Keychain attributes, approvals blocked. Paired sessions over TLS 1.2 with a PSK (spike, desk-pet docs/reviews/tls-psk-spike.md); §6.1 signed commands dropped.
- 2026-11-30: first draft (v1). Same day: allowlist chat line, remote host labels private, listener lifecycle, key storage, relation to #93.
