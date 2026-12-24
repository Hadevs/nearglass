# The Nearglass protocol, version 1

One TCP connection for each viewer. The viewer connects, the host answers. Both sides must speak the same version. The code is in [`WireMessage.swift`](Sources/Nearglass/Wire/WireMessage.swift).

## Finding a host

A host can advertise itself with Bonjour as `_nearglass._tcp`. Its service name is the name to show to people. There is no TXT record.

## Encryption

TLS 1.2 with a pre-shared key and the cipher suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (0xCCAC). Both sides check the suite after the handshake and close the connection if it is another one.

| Value | How it is made |
| --- | --- |
| Shared key | At least 32 random bytes, or PBKDF2-HMAC-SHA256 of a code: 600 000 rounds, salt `Nearglass code v1`, 32 bytes. Codes are normalised to NFKC and turned into upper case, and everything except letters and digits is removed. |
| PSK | HMAC-SHA256 of the text `Nearglass TLS v1`, with the shared key as the key |
| PSK identity | `nearglass` |

A host can also be set to use plain TCP. The messages are the same.

## Messages

All numbers are big-endian and unsigned.

| Field | Size |
| --- | --- |
| Length of everything after this field | 4 bytes |
| Type | 1 byte |
| Body | the rest |

A length of zero is an error. A receiver closes the connection when a message is larger than it accepts: 4 KB for the first message of a viewer, 64 KB for later ones, 16 MB for messages of the host. App messages have a lower limit both ways, see below. Messages of an unknown type are skipped, so that later versions can add some.

A *blob* is a length of 2 bytes and then that many bytes. A *text* is a blob of UTF-8, cut to 1024 bytes.

### From the viewer

| Type | Message | Body |
| --- | --- | --- |
| `0x01` | Hello | The 8 bytes `NEARGLASS`, the version (1 byte), the name of the viewer (text) |
| `0x02` | Frame received | The id of the frame (4 bytes) |
| `0x03` | Keyframe request | Empty |
| `0x04` | Ping | Any 8 bytes |

### From the host

| Type | Message | Body |
| --- | --- | --- |
| `0x81` | Welcome | The version (1 byte), the name of the host (text) |
| `0x82` | Goodbye | The reason (text) |
| `0x83` | Screen | Width and height in points (4 bytes each, IEEE 754), width and height of the video in pixels (2 bytes each) |
| `0x84` | Frame | See below |
| `0x85` | Pong | The 8 bytes of the ping |

### Both ways

| Type | Message | Body |
| --- | --- | --- |
| `0x40` | App message | Anything, at most 65535 bytes |

### Frame

| Field | Size |
| --- | --- |
| Id, one more than the one before, starts over after 2^32 - 1 | 4 bytes |
| Time of the capture in microseconds, on the clock of the host | 8 bytes |
| 1 for a keyframe, 0 for others | 1 byte |
| Keyframes only: H.264 sequence parameter set | blob |
| Keyframes only: H.264 picture parameter set | blob |
| H.264 NAL units, each behind its length in 4 bytes | the rest |

## A session

1. The viewer sends a hello. The host answers with one welcome, or with a goodbye and closes. A host drops connections that have not finished this after 10 seconds for the TLS handshake and 10 for the hello.
2. The host sends a screen message before the first frame and whenever the size changes. A keyframe follows.
3. The viewer confirms every frame as soon as it has handed it to the decoder, also those it could not show. The host uses the confirmations to measure the connection, and stops sending while too many frames are unconfirmed.
4. A viewer that cannot decode a frame asks for a keyframe, at most once a second. The host ignores requests that come less than half a second after the last one. There are no regular keyframes.
5. The viewer sends a ping every second. The host answers, but not a second ping before the first answer has left. Either side closes the connection after 6 seconds without a byte from the other.
6. A host that ends the stream says goodbye and gives the viewer a second to close the connection.
