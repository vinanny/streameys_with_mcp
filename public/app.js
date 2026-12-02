const state = {
  sessionId: null,
  fileName: "",
  annexB: false,
  summary: null,
  frames: [],
  hasTimestamps: false,
  order: "stream",
  filter: "all",
  current: null,
  syntax: null,
  component: "yuv",
  picture: null,
  busy: false
};

let pictureToken = 0;

function $(id) { return document.getElementById(id); }

function asArray(value) {
  if (Array.isArray(value)) return value;
  if (value == null) return [];
  return [value];
}

function setStatus(text, isError) {
  const node = $("status");
  node.textContent = text || "";
  node.classList.toggle("error", !!isError);
}

async function mcp(name, args) {
  let response;
  try {
    response = await fetch("/mcp", {
      method: "POST",
      headers: {
        "Content-Type": "text/plain;charset=UTF-8",
        "Accept": "application/json"
      },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: Date.now(),
        method: "tools/call",
        params: { name, arguments: args }
      })
    });
  } catch (error) {
    throw new Error("无法连接分析服务。请先运行 server.ps1");
  }
  if (!response.ok) throw new Error("无法连接分析服务。请先运行 server.ps1");
  const message = await response.json();
  if (message.error) throw new Error(message.error.message || "无法解析这个文件");
  const text = asArray(message.result && message.result.content).map((item) => item.text || "").join("");
  if (message.result && message.result.isError) throw new Error(text || "无法解析这个文件");
  return JSON.parse(text);
}

function encodeBase64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = "";
  const size = 8192;
  for (let i = 0; i < bytes.length; i += size) {
    const slice = bytes.subarray(i, Math.min(i + size, bytes.length));
    binary += String.fromCharCode.apply(null, slice);
  }
  return btoa(binary);
}

function decodeBase64(value) {
  const binary = atob(value);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

function formatNumber(value, digits) {
  if (value == null || value === "") return "—";
  const number = Number(value);
  if (!Number.isFinite(number)) return "—";
  if (digits == null) return String(number);
  const text = number.toFixed(digits);
  return text.replace(/\.0+$/, "").replace(/(\.\d*?)0+$/, "$1");
}

function orderedFrames(useFilter) {
  let list = state.frames.slice();
  if (state.order === "display" && state.hasTimestamps) {
    list.sort((a, b) => (Number(a.pts) - Number(b.pts)) || (a.index - b.index));
  }
  if (useFilter) list = list.filter(matchesFilter);
  return list;
}

function matchesFilter(frame) {
  if (state.filter === "all") return true;
  if (state.filter === "IP") return frame.type === "I" || frame.type === "P";
  if (state.filter === "key") return !!frame.keyFrame;
  return frame.type === state.filter;
}

function frameByIndex(index) {
  return state.frames.find((frame) => frame.index === index) || null;
}

function syntaxFor(index) {
  if (!state.syntax) return null;
  return asArray(state.syntax.frames).find((frame) => frame.index === index) || null;
}

function renderSummary() {
  const summary = state.summary;
  const node = $("summary");
  if (!summary) {
    node.textContent = "打开一个 .264、.h264 或 .mp4 文件。";
    return;
  }
  const rate = summary.frameRate == null ? "码流没有帧率" : formatNumber(summary.frameRate, 3);
  const duration = summary.duration == null ? "—" : formatNumber(summary.duration, 3) + " 秒";
  const qp = summary.qpMin == null ? "—" : summary.qpMin + " – " + summary.qpMax;
  const items = [
    ["文件", state.fileName],
    ["profile", summary.profile || "—"],
    ["level", summary.levelText || "—"],
    ["色度", (summary.chroma || "—") + (summary.pixFmt ? " (" + summary.pixFmt + ")" : "")],
    ["分辨率", summary.width + "×" + summary.height],
    ["帧率", rate],
    ["时长", duration],
    ["总帧数", summary.frameCount],
    ["I / P / B", summary.countI + " / " + summary.countP + " / " + summary.countB],
    ["平均帧大小", formatNumber(summary.averageFrameBytes, 1) + " 字节"],
    ["QP", qp]
  ];
  node.replaceChildren();
  items.forEach(([name, value]) => {
    const span = document.createElement("span");
    span.textContent = name + " ";
    const strong = document.createElement("b");
    strong.textContent = value == null ? "—" : String(value);
    span.appendChild(strong);
    node.appendChild(span);
  });
}

function renderFrameInfo() {
  const node = $("frame-info");
  const frame = frameByIndex(state.current);
  if (!frame) {
    node.textContent = "尚未选择帧。";
    return;
  }
  const extra = syntaxFor(frame.index);
  const items = [
    ["帧号", frame.index],
    ["类型", frame.type || "—"],
    ["关键帧", frame.keyFrame ? "是" : "否"],
    ["IDR", extra ? (extra.idr ? "是" : "否") : "—"],
    ["字节数", frame.bytes],
    ["偏移", frame.offset == null ? "—" : frame.offset],
    ["时间戳", frame.ptsTime || "—"],
    ["QP", extra && extra.qp != null ? extra.qp : "—"],
    ["片数", extra ? extra.sliceCount : "—"]
  ];
  node.replaceChildren();
  items.forEach(([name, value]) => {
    const span = document.createElement("span");
    span.textContent = name + " ";
    const strong = document.createElement("b");
    strong.textContent = String(value);
    span.appendChild(strong);
    node.appendChild(span);
  });
}

function renderChart() {
  const frames = orderedFrames(true);
  const canvas = $("chart");
  const slot = 5;
  canvas.width = Math.max(frames.length * slot, 1);
  canvas.height = 160;
  canvas.style.width = canvas.width + "px";
  const ctx = canvas.getContext("2d");
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  const maxBytes = frames.reduce((max, frame) => Math.max(max, Number(frame.bytes) || 0), 1);
  const colors = { I: "#e15a3a", P: "#3c8ddb", B: "#d7a441" };
  frames.forEach((frame, position) => {
    const height = Math.max(2, Math.round(((Number(frame.bytes) || 0) / maxBytes) * 148));
    ctx.fillStyle = colors[frame.type] || "#8d97a1";
    ctx.fillRect(position * slot, 154 - height, 4, height);
    if (frame.index === state.current) {
      ctx.strokeStyle = "#f3efe4";
      ctx.strokeRect(position * slot + 0.5, 154 - height + 0.5, 3, height - 1);
    }
  });
  $("chart-count").textContent = frames.length + " / " + state.frames.length + " 帧";
}

function renderTree() {
  const root = $("tree");
  root.replaceChildren();
  if (!state.syntax) {
    root.textContent = state.sessionId ? "正在读取语法…" : "打开文件后显示 SPS、PPS 和片头。";
    return;
  }
  const visible = new Set(state.frames.map((frame) => frame.index));
  asArray(state.syntax.nodes).forEach((node) => {
    if (node.kind === "frame" && !visible.has(node.frameIndex)) return;
    root.appendChild(renderNode(node));
  });
}

function renderNode(node) {
  const details = document.createElement("details");
  details.open = node.kind !== "frame" || node.frameIndex === state.current;
  if (node.frameIndex != null) details.dataset.frame = String(node.frameIndex);
  const summary = document.createElement("summary");
  summary.textContent = node.title + metaText(node);
  summary.addEventListener("click", () => chooseNode(node));
  details.appendChild(summary);
  asArray(node.fields).forEach((field) => {
    const row = document.createElement("div");
    row.className = "field";
    row.textContent = field.name + " = " + field.value;
    row.addEventListener("click", () => chooseNode(node));
    details.appendChild(row);
  });
  asArray(node.children).forEach((child) => details.appendChild(renderNode(child)));
  return details;
}

function metaText(node) {
  if (node.offset == null) return "";
  return "  @" + node.offset;
}

function highlightTree(index) {
  document.querySelectorAll("#tree details[data-frame]").forEach((details) => {
    details.open = Number(details.dataset.frame) === index;
  });
  const current = document.querySelector('#tree details[data-frame="' + index + '"]');
  if (current) current.scrollIntoView({ block: "nearest" });
}

function clamp(value) {
  return value < 0 ? 0 : value > 255 ? 255 : value;
}

function luma(value, fullRange) {
  if (fullRange) return clamp(value);
  return clamp(Math.round(((value - 16) * 255) / 219));
}

function yuvToRgb(y, u, v, fullRange) {
  const d = u - 128;
  const e = v - 128;
  if (fullRange) {
    return [
      clamp(Math.round(y + 1.402 * e)),
      clamp(Math.round(y - 0.344136 * d - 0.714136 * e)),
      clamp(Math.round(y + 1.772 * d))
    ];
  }
  const c = y - 16;
  return [
    clamp(Math.round((298 * c + 409 * e + 128) / 256)),
    clamp(Math.round((298 * c - 100 * d - 208 * e + 128) / 256)),
    clamp(Math.round((298 * c + 516 * d + 128) / 256))
  ];
}

function drawPicture() {
  const picture = state.picture;
  const canvas = $("picture");
  if (!picture) {
    canvas.width = 0;
    canvas.height = 0;
    return;
  }
  const w = picture.width;
  const h = picture.height;
  const bytes = picture.bytes;
  canvas.width = w;
  canvas.height = h;
  const ctx = canvas.getContext("2d");
  const image = ctx.createImageData(w, h);
  const data = image.data;
  const ySize = w * h;
  const chromaWidth = w >> 1;
  const cSize = chromaWidth * (h >> 1);
  const mode = state.component;
  let p = 0;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      let r;
      let g;
      let b;
      if (mode === "y") {
        r = g = b = luma(bytes[y * w + x], picture.fullRange);
      } else if (mode === "u" || mode === "v") {
        const plane = mode === "u" ? ySize : ySize + cSize;
        const sample = bytes[plane + (y >> 1) * chromaWidth + (x >> 1)];
        r = g = b = sample;
      } else {
        const ci = (y >> 1) * chromaWidth + (x >> 1);
        [r, g, b] = yuvToRgb(bytes[y * w + x], bytes[ySize + ci], bytes[ySize + cSize + ci], picture.fullRange);
      }
      data[p++] = r;
      data[p++] = g;
      data[p++] = b;
      data[p++] = 255;
    }
  }
  ctx.putImageData(image, 0, 0);
}

async function loadHex(offset, length) {
  if (offset == null) return "参数集在容器头里，不在这一帧的样本中。";
  const data = await mcp("get_bytes", {
    sessionId: state.sessionId,
    offset,
    length: length || 4096
  });
  let text = data.hex || "";
  if (data.truncated) text += "\n只显示了这一段里读到的字节。";
  return text;
}

function showHexText(text) {
  $("hex").textContent = text;
}

async function selectFrame(index, options) {
  const frame = frameByIndex(index);
  if (!frame || !state.sessionId) return;
  state.current = frame.index;
  renderFrameInfo();
  renderChart();
  highlightTree(frame.index);
  const token = ++pictureToken;
  setStatus("正在解码画面…");
  const length = Math.min(Number(frame.bytes) || 4096, 65536);
  const [hexText, picture] = await Promise.all([
    loadHex(frame.offset, length),
    mcp("get_picture", { sessionId: state.sessionId, index: frame.index })
  ]);
  if (token !== pictureToken) return;
  showHexText(hexText);
  state.picture = {
    width: picture.width,
    height: picture.height,
    fullRange: !!picture.fullRange,
    bytes: decodeBase64(picture.i420Base64)
  };
  drawPicture();
  if (!options || !options.keepStatus) setStatus("");
}

function applyIndex(index) {
  state.annexB = !!index.annexB;
  state.hasTimestamps = !!index.hasTimestamps;
  state.summary = index.summary;
  state.frames = asArray(index.frames);
  state.current = null;
  state.picture = null;
  renderSummary();
  renderFrameInfo();
  renderChart();
  drawPicture();
}

function applySyntax(syntax) {
  state.syntax = syntax;
  if (state.summary && syntax.qpMin != null) {
    state.summary.qpMin = syntax.qpMin;
    state.summary.qpMax = syntax.qpMax;
  }
  renderSummary();
  renderFrameInfo();
  renderTree();
  highlightTree(state.current);
}

async function openStream(args) {
  if (state.busy) return;
  state.busy = true;
  try {
    setStatus("正在分析…");
    state.syntax = null;
    state.picture = null;
    renderTree();
    const opened = await mcp("open_stream", args);
    state.sessionId = opened.sessionId;
    state.fileName = opened.fileName || args.fileName || "";
    const index = await mcp("get_index", { sessionId: state.sessionId });
    applyIndex(index);
    if (state.frames.length) await selectFrame(state.frames[0].index, { keepStatus: true });
    setStatus("正在读取语法…");
    const syntax = await mcp("get_syntax", { sessionId: state.sessionId });
    applySyntax(syntax);
    setStatus("");
  } catch (error) {
    setStatus(error.message || "无法解析这个文件", true);
  } finally {
    state.busy = false;
  }
}

async function openFile() {
  const input = $("file-input");
  const file = input.files && input.files[0];
  if (!file) {
    setStatus("请选择文件", true);
    return;
  }
  setStatus("正在读取文件…");
  const buffer = await file.arrayBuffer();
  await openStream({
    fileName: file.name,
    contentBase64: encodeBase64(buffer)
  });
}

async function openPath() {
  const path = $("path-input").value.trim();
  if (!path) {
    setStatus("请填写本机路径", true);
    return;
  }
  await openStream({ path, fileName: path.split(/[/\\]/).pop() });
}

function numberOrNull(id) {
  const value = $(id).value.trim();
  if (value === "") return null;
  return Number(value);
}

async function reanalyze() {
  if (!state.sessionId || state.busy) return;
  const frameStart = numberOrNull("frame-start");
  const frameEnd = numberOrNull("frame-end");
  const byteStart = numberOrNull("byte-start");
  const byteEnd = numberOrNull("byte-end");
  const args = { sessionId: state.sessionId };
  if (frameStart != null) args.frameStart = frameStart;
  if (frameEnd != null) args.frameEnd = frameEnd;
  if (byteStart != null) args.byteStart = byteStart;
  if (byteEnd != null) args.byteEnd = byteEnd;
  state.busy = true;
  try {
    setStatus("正在分析…");
    const index = await mcp("get_index", args);
    applyIndex(index);
    if (state.frames.length) await selectFrame(state.frames[0].index, { keepStatus: true });
    setStatus("正在读取语法…");
    const syntax = await mcp("get_syntax", { sessionId: state.sessionId });
    applySyntax(syntax);
    setStatus("");
  } catch (error) {
    setStatus(error.message || "无法解析这个文件", true);
  } finally {
    state.busy = false;
  }
}

function clearRange() {
  ["frame-start", "frame-end", "byte-start", "byte-end"].forEach((id) => { $(id).value = ""; });
  reanalyze();
}

function moveFiltered(step) {
  const list = orderedFrames(true);
  if (!list.length) return;
  let position = list.findIndex((frame) => frame.index === state.current);
  if (position < 0) position = step > 0 ? -1 : list.length;
  const next = list[position + step];
  if (next) selectFrame(next.index).catch((error) => setStatus(error.message, true));
}

function jumpType(kind, step) {
  const list = orderedFrames(false);
  const position = list.findIndex((frame) => frame.index === state.current);
  const start = position < 0 ? (step > 0 ? -1 : list.length) : position;
  for (let i = start + step; i >= 0 && i < list.length; i += step) {
    const frame = list[i];
    const hit = kind === "key" ? frame.keyFrame : frame.type === kind;
    if (hit) {
      selectFrame(frame.index).catch((error) => setStatus(error.message, true));
      return;
    }
  }
}

function jumpFrame() {
  const index = numberOrNull("jump-frame");
  if (index == null || !frameByIndex(index)) {
    setStatus("没有这一帧", true);
    return;
  }
  selectFrame(index).catch((error) => setStatus(error.message, true));
}

function jumpOffset() {
  const offset = numberOrNull("jump-offset");
  if (offset == null) return;
  let found = state.frames.find((frame) => frame.offset != null && offset >= frame.offset && offset < frame.offset + Number(frame.bytes));
  if (!found) {
    const before = state.frames.filter((frame) => frame.offset != null && frame.offset <= offset);
    found = before[before.length - 1] || state.frames[0];
  }
  if (!found) {
    setStatus("没有这一帧", true);
    return;
  }
  selectFrame(found.index).catch((error) => setStatus(error.message, true));
}

function summaryText() {
  const summary = state.summary;
  if (!summary) return "";
  return [
    "文件: " + state.fileName,
    "profile: " + (summary.profile || "—"),
    "level: " + (summary.levelText || "—"),
    "色度: " + (summary.chroma || "—"),
    "分辨率: " + summary.width + "x" + summary.height,
    "帧率: " + formatNumber(summary.frameRate, 3),
    "时长: " + formatNumber(summary.duration, 3),
    "总帧数: " + summary.frameCount,
    "I: " + summary.countI,
    "P: " + summary.countP,
    "B: " + summary.countB,
    "平均帧大小: " + formatNumber(summary.averageFrameBytes, 1),
    "QP最小: " + (summary.qpMin == null ? "—" : summary.qpMin),
    "QP最大: " + (summary.qpMax == null ? "—" : summary.qpMax)
  ].join("\r\n");
}

function frameText() {
  const frame = frameByIndex(state.current);
  if (!frame) return "";
  const extra = syntaxFor(frame.index);
  return [
    "帧号: " + frame.index,
    "类型: " + (frame.type || "—"),
    "关键帧: " + (frame.keyFrame ? "是" : "否"),
    "IDR: " + (extra ? (extra.idr ? "是" : "否") : "—"),
    "字节数: " + frame.bytes,
    "偏移: " + (frame.offset == null ? "—" : frame.offset),
    "时间戳: " + (frame.ptsTime || "—"),
    "QP: " + (extra && extra.qp != null ? extra.qp : "—"),
    "片数: " + (extra ? extra.sliceCount : "—")
  ].join("\r\n");
}

function downloadBlob(name, blob) {
  const link = document.createElement("a");
  link.href = URL.createObjectURL(blob);
  link.download = name;
  link.click();
  URL.revokeObjectURL(link.href);
}

function chooseNode(node) {
  const target = node.frameIndex != null ? node.frameIndex : null;
  if (target != null && frameByIndex(target)) {
    selectFrame(target).catch((error) => setStatus(error.message, true));
    return;
  }
  const length = node.bytes ? Math.min(Number(node.bytes), 65536) : 256;
  loadHex(node.offset, length).then(showHexText).catch((error) => setStatus(error.message, true));
}

function chartFrameAt(event) {
  const frames = orderedFrames(true);
  const rect = $("chart").getBoundingClientRect();
  const slot = $("chart").width / Math.max(frames.length, 1);
  const position = Math.floor((event.clientX - rect.left) * ($("chart").width / rect.width) / slot);
  if (position < 0 || position >= frames.length) return null;
  return frames[position];
}

function showTip(event) {
  const tip = $("tip");
  const frame = chartFrameAt(event);
  if (!frame) {
    tip.hidden = true;
    return;
  }
  const extra = syntaxFor(frame.index);
  tip.hidden = false;
  tip.textContent = [
    "帧号 " + frame.index,
    "类型 " + (frame.type || "—"),
    "字节 " + frame.bytes,
    "偏移 " + (frame.offset == null ? "—" : frame.offset),
    "时间戳 " + (frame.ptsTime || "—"),
    "QP " + (extra && extra.qp != null ? extra.qp : "—")
  ].join("\n");
  const wrap = tip.parentElement.getBoundingClientRect();
  tip.style.left = Math.min(event.clientX - wrap.left + 12, wrap.width - 180) + "px";
  tip.style.top = Math.max(event.clientY - wrap.top - 72, 4) + "px";
}

$("open-file").addEventListener("click", () => openFile());
$("open-path").addEventListener("click", () => openPath());
$("path-input").addEventListener("keydown", (event) => {
  if (event.key === "Enter") openPath();
});
$("reanalyze").addEventListener("click", () => reanalyze());
$("clear-range").addEventListener("click", () => clearRange());
$("order").addEventListener("change", () => {
  state.order = $("order").value;
  if (state.order === "display" && !state.hasTimestamps) setStatus("码流没有时间戳，仍按码流顺序");
  renderChart();
});
$("filter").addEventListener("change", () => {
  state.filter = $("filter").value;
  renderChart();
});
$("first").addEventListener("click", () => {
  const list = orderedFrames(true);
  if (list[0]) selectFrame(list[0].index).catch((error) => setStatus(error.message, true));
});
$("last").addEventListener("click", () => {
  const list = orderedFrames(true);
  if (list.length) selectFrame(list[list.length - 1].index).catch((error) => setStatus(error.message, true));
});
$("prev").addEventListener("click", () => moveFiltered(-1));
$("next").addEventListener("click", () => moveFiltered(1));
$("prev-i").addEventListener("click", () => jumpType("I", -1));
$("next-i").addEventListener("click", () => jumpType("I", 1));
$("prev-p").addEventListener("click", () => jumpType("P", -1));
$("next-p").addEventListener("click", () => jumpType("P", 1));
$("prev-b").addEventListener("click", () => jumpType("B", -1));
$("next-b").addEventListener("click", () => jumpType("B", 1));
$("prev-key").addEventListener("click", () => jumpType("key", -1));
$("next-key").addEventListener("click", () => jumpType("key", 1));
$("jump-frame-btn").addEventListener("click", () => jumpFrame());
$("jump-offset-btn").addEventListener("click", () => jumpOffset());
$("save-summary").addEventListener("click", () => {
  if (!state.summary) return;
  downloadBlob("summary.txt", new Blob([summaryText()], { type: "text/plain;charset=utf-8" }));
});
$("save-frame").addEventListener("click", () => {
  if (state.current == null) return;
  downloadBlob("frame-" + state.current + ".txt", new Blob([frameText()], { type: "text/plain;charset=utf-8" }));
});
$("save-picture").addEventListener("click", () => {
  if (!state.picture) return;
  downloadBlob("frame-" + state.current + ".yuv", new Blob([state.picture.bytes], { type: "application/octet-stream" }));
});
document.querySelectorAll("[data-component]").forEach((button) => {
  button.addEventListener("click", () => {
    state.component = button.dataset.component;
    document.querySelectorAll("[data-component]").forEach((item) => item.classList.toggle("on", item === button));
    drawPicture();
  });
});
$("chart").addEventListener("mousemove", showTip);
$("chart").addEventListener("mouseleave", () => { $("tip").hidden = true; });
$("chart").addEventListener("click", (event) => {
  const frame = chartFrameAt(event);
  if (frame) selectFrame(frame.index).catch((error) => setStatus(error.message, true));
});
