# StreamEyes (MCP Edition)

A local H.264 bitstream analyzer that exposes the same analysis to both a browser UI and an MCP client (e.g. Cursor). One PowerShell process serves the web page and a JSON-RPC `POST /mcp` endpoint. Parsing and decoding are done entirely by the official `ffmpeg` / `ffprobe` binaries on `PATH` — there is no hand-written bitstream parser and no trimmed FFmpeg build.

## Features

- **Open a stream** — accept a local file path (MCP) or an uploaded file (web page); handles Annex-B `.264` / `.h264` and MP4 with an H.264 video track.
- **Stream index** — profile/level, chroma format, resolution, frame rate, duration, frame count, I/P/B counts, average frame size, per-frame byte size, offset and QP.
- **Syntax tree** — SPS, SPS extension, PPS, and slice headers via the `trace_headers` bitstream filter; per-frame QP derived from the active PPS and slice delta; IDR flagged by NAL type 5.
- **Hex view** — raw original-file bytes at a file offset, 16 bytes per line with offset and printable ASCII; up to 65536 bytes per request.
- **Picture decode** — decode one frame to raw 8-bit 4:2:0 I420, returned with width, height and full-range flag; Y / U / V switching is done in the page from the same I420.
- **Frame navigation** — byte-size bar chart colored by I/P/B, stream or PTS display order, type filters, jump by frame index or byte offset.
- **MCP interface** — five tools callable over HTTP by any MCP-compatible client, in addition to the built-in web UI.

## Architecture

```
Browser (public/: index.html, app.js, styles.css)
        │  fetch
        ├──► 127.0.0.1:8767  static files + analysis
        │
Cursor / other MCP client
        │  JSON-RPC 2.0, POST /mcp
        └──► 127.0.0.1:8767
                      │
                server.ps1  (single-threaded HttpListener)
                      │  ProcessStartInfo
              ┌───────┴────────┐
              │ ffprobe        │  probe: format/streams/frames/packets
              │ ffmpeg         │  trace_headers syntax, single-frame decode
              └────────────────┘
```

- Sessions live in process memory. The opened file is copied to `%TEMP%\streameyes-mcp\{id}\media.bin`; byte-range slices and decoded frames are written to `slice.bin` / `frame.yuv` in the same session folder.
- `GET /mcp` returns 405; client notifications without an `id` return 202. The web page posts JSON as `text/plain` to avoid a CORS preflight.
- Protocol versions accepted by `initialize`: `2024-11-05`, `2025-03-26`, `2025-06-18` (default `2024-11-05`).

## MCP Tools

| Tool | Required params | Description |
| --- | --- | --- |
| `open_stream` | — | Open an H.264 file and create a session. Pass either `path` (local path) or `contentBase64` + `fileName` (upload). Returns `sessionId`, file name and whether the stream is Annex-B. |
| `get_index` | `sessionId` | Return stream summary and per-frame index. Optional inclusive `frameStart`/`frameEnd`; optional inclusive `byteStart`/`byteEnd` (Annex-B only). |
| `get_syntax` | `sessionId` | Read SPS / PPS / slice headers with `trace_headers`, and report per-frame QP. Cached per session/index. |
| `get_bytes` | `sessionId`, `offset` | Read raw bytes at the original file offset for the hex view. `length` defaults to 256, capped at 65536. |
| `get_picture` | `sessionId`, `index` | Decode the frame at decode order `index`; return width, height, full-range flag and the I420 bytes as Base64. |

Successful `tools/call` results are `{content:[{type:"text",text}], isError:false}` where `text` is a JSON payload; failures return `isError:true` with a short Chinese message. FFmpeg logs and stack traces are never returned to the client.

## Project Structure

```
streameyes_with_mcp/
├── .cursor/
│   └── mcp.json          # Registers the HTTP MCP server for Cursor
├── public/               # Vanilla HTML / CSS / JS frontend
│   ├── index.html
│   ├── app.js
│   └── styles.css
├── docs/
│   └── 方案.md           # Design notes (Chinese)
└── server.ps1            # Web server + MCP endpoint + analysis logic
```

## Prerequisites

- Windows with PowerShell (script saved as UTF-8 with BOM so Chinese strings render correctly on Windows PowerShell 5.1)
- `ffmpeg.exe` and `ffprobe.exe` on `PATH` (verified with FFmpeg 9.1)
- Cursor (or another MCP client) if you want to call the tools outside the browser

## Run

```powershell
.\server.ps1
```

- Web UI: open <http://127.0.0.1:8767>
- MCP endpoint: `http://127.0.0.1:8767/mcp`

The server exits early with a message if `ffmpeg`/`ffprobe` are missing or the port is already in use. Do not start a second process on the same port.

### Register in Cursor

`.cursor/mcp.json` already points at the local HTTP server:

```json
{
  "mcpServers": {
    "streameyes": {
      "type": "http",
      "url": "http://127.0.0.1:8767/mcp"
    }
  }
}
```

Start `server.ps1` first, then reload Cursor; the five tools become available to the agent.

## How Analysis Works

- **Probe:** `ffprobe -print_format json -show_format -show_streams -show_frames -show_packets -select_streams v:0`. Packets and frames are returned together in `packets_and_frames`, distinguished by `type`.
- **Annex-B detection:** source files ending in `.h264` / `.264` are probed, parsed and decoded with `-f h264` before `-i`; the copied `media.bin` has no original extension, so the format hint is required. `format_name == "h264"` means Annex-B, otherwise it is treated as a container.
- **Syntax:** `ffmpeg -map 0:v:0 -c copy -bsf:v trace_headers -f null -`; `Packet:` lines are aligned in order with the probe packets, and file offsets come from the packet `pos`. Only SPS, SPS extension, PPS and slice headers are kept; SEI and other units are dropped.
- **QP:** from the first slice of each frame: `pic_init_qp_minus26 + 26 + slice_qp_delta`, using the PPS referenced by that slice (falling back to the most recent PPS).
- **Decode:** one frame is decoded to a temporary `frame.yuv`; the byte count must equal `width × height × 3 / 2`, otherwise the frame is reported as undecodable.

## Scope and Limitations

- H.264 only; no other codecs, no FLV input.
- Pictures are decoded only for 8-bit `yuv420p`; other pixel formats or bit depths report "8-bit 4:2:0 only".
- Interlaced/field-coded streams are rejected.
- Macro-blocks, predicted picture, pre-deblock picture, residual, slice boundaries, partitions and motion vectors are **not** implemented in this edition (they exist in the sibling StreamEyes project backed by a trimmed FFmpeg decoder).
- Display order uses PTS; frames fall back to stream order when timestamps are absent.
- Hex reads are capped at 65536 bytes per request.

## Tech Stack

- **Server:** PowerShell `HttpListener`, JSON-RPC 2.0 over HTTP
- **Analysis:** official `ffmpeg` / `ffprobe` on `PATH`
- **Frontend:** vanilla HTML / CSS / JavaScript, Canvas + `ImageData`
- **MCP:** HTTP transport, registered via `.cursor/mcp.json`

## License

MIT
