const grid = document.getElementById("grid");
const pageJson = document.getElementById("page-data").textContent;
const assetQuery = new URL(document.currentScript.src).search;

let wasmInstance;
const decoder = new TextDecoder();
const encoder = new TextEncoder();
// seed the render snapshot from the server html. if wasm produces the same
// first frame, the live DOM does not need even a reconciliation pass.
let currentHtml = grid.innerHTML;

const MIN_COLS = 30;

// measured once after the font is loaded. recomputed lazily if either reads
// back as zero (e.g. measured before the font was actually ready).
let cellWidth = null;
let cellHeight = null;

function measureCell() {
    const probe = document.createElement("span");
    probe.style.position = "absolute";
    probe.style.visibility = "hidden";
    probe.style.whiteSpace = "pre";
    probe.textContent = "X".repeat(100);
    grid.appendChild(probe);
    const rect = probe.getBoundingClientRect();
    probe.remove();
    cellWidth = rect.width / 100;
    cellHeight = rect.height;
}

function maxCols() {
    if (!cellWidth) measureCell();
    return Math.max(MIN_COLS, Math.floor(document.body.clientWidth / cellWidth));
}

// minimum row count for the wasm build — the TUI fills at least the
// viewport height, longer content extends past it and the browser scrolls.
function minRows() {
    if (!cellHeight) measureCell();
    return Math.max(1, Math.floor(document.documentElement.clientHeight / cellHeight));
}

function readWasmString(ptr, len) {
    const memory = wasmInstance.exports.memory;
    return decoder.decode(new Uint8Array(memory.buffer, ptr, len));
}

function focusElements(id) {
    // a native control is the authoritative geometry for its widget. the cell
    // layer also contains spans with this id, but those are only its backdrop.
    const control = grid.querySelector(`[data-key="control:${id}"]`);
    return control ? [control] : Array.from(grid.querySelectorAll(`[data-focus-id="${id}"]`));
}

// whether an input's caret sits past its last character, with nothing selected
function caretAtEnd(input) {
    return input.selectionStart === input.value.length && input.selectionEnd === input.value.length;
}

function focusedNativeScroll() {
    const id = grid.dataset.focusId;
    if (!id) return null;
    const focused = focusElements(id);
    if (focused.length === 0) return null;
    const container = focused[0].closest('.scroll:not([data-scroll-direction="horiz"])');
    return container ? { focused, container } : null;
}

// scroll a step while the focused widget continues past the viewport edge.
function scrollFocusedWidget(down) {
    const stepLines = 3; // see step_lines in widget.zig's scrollThroughRow for the terminal equivalent
    const native = focusedNativeScroll();
    if (!native) return false;
    const viewport = native.container.getBoundingClientRect();
    const edge = (down ? native.focused[native.focused.length - 1] : native.focused[0]).getBoundingClientRect();
    const overflow = down ? edge.bottom - viewport.bottom : viewport.top - edge.top;
    if (overflow <= 0.5) return false;
    if (!cellHeight) measureCell();
    native.container.scrollTop += (down ? 1 : -1) * Math.min(stepLines * cellHeight, overflow);
    return true;
}

// page the focused native scroll, then focus its leading visible widget.
function pageFocusedScroll(down) {
    const native = focusedNativeScroll();
    if (!native) return false;
    const container = native.container;

    container.scrollTop += (down ? 1 : -1) * container.clientHeight;
    const viewport = container.getBoundingClientRect();
    let chosen = null;
    for (const el of container.querySelectorAll(".clickable[data-focus-id]")) {
        const rect = el.getBoundingClientRect();
        if (rect.bottom <= viewport.top || rect.top >= viewport.bottom) continue;
        chosen = el;
        if (!down) break;
    }
    if (chosen) wasmInstance.exports._setFocus(Number(chosen.dataset.focusId));
    wasmInstance.exports._tick(minRows(), maxCols());
    return true;
}

// stateful controls, scroll panels, and form owners are keyed. everything
// unkeyed is replaced wholesale, including each panel's cell layer.
function nodeKey(node) {
    if (node.nodeType !== Node.ELEMENT_NODE) return null;
    return node.dataset.key || null;
}

function nodesMatch(current, desired) {
    if (nodeKey(current) !== nodeKey(desired) || current.tagName !== desired.tagName) return false;
    return current.tagName !== "INPUT" || current.type === desired.type;
}

function syncAttributes(current, desired) {
    const preserveValue = desired.hasAttribute("data-preserve-value");
    for (const attr of Array.from(current.attributes)) {
        if (!desired.hasAttribute(attr.name)) current.removeAttribute(attr.name);
    }
    for (const attr of Array.from(desired.attributes)) {
        // updating the default value of a dirty input is usually harmless, but
        // avoiding it entirely gives browsers no opportunity to disturb the
        // live value, selection, undo stack, or an open file picker.
        if (preserveValue && attr.name === "value") continue;
        if (current.getAttribute(attr.name) !== attr.value) current.setAttribute(attr.name, attr.value);
    }

    if (current.tagName === "INPUT" && !preserveValue && current.type !== "file" && current.value !== desired.value) {
        current.value = desired.value;
    }
    // the live checked state is what posts, so it follows the grid's selection
    if (current.tagName === "INPUT" && current.type === "radio") current.checked = desired.checked;
}

function patchNode(current, desired) {
    syncAttributes(current, desired);
    if (current.tagName === "TEXTAREA") {
        if (!desired.hasAttribute("data-preserve-value")) {
            if (current.value !== desired.value) current.value = desired.value;
            if (current.defaultValue !== desired.defaultValue) current.defaultValue = desired.defaultValue;
        }
        return;
    }

    patchChildren(current, desired);
}

function patchChildren(current, desired) {
    const keyed = new Map();
    for (const child of Array.from(current.childNodes)) {
        const key = nodeKey(child);
        if (key) keyed.set(key, child);
    }

    let cursor = current.firstChild;
    for (const wanted of Array.from(desired.childNodes)) {
        const key = nodeKey(wanted);
        if (!key) {
            const replacement = wanted.cloneNode(true);
            if (cursor && !nodeKey(cursor)) {
                const next = cursor.nextSibling;
                current.replaceChild(replacement, cursor);
                cursor = next;
            } else {
                current.insertBefore(replacement, cursor);
            }
            continue;
        }

        let found = keyed.get(key);
        if (found && !nodesMatch(found, wanted)) found = null;
        if (!found) {
            found = wanted.cloneNode(true);
            current.insertBefore(found, cursor);
        } else {
            keyed.delete(key);
            while (cursor && cursor !== found && !nodeKey(cursor)) {
                const next = cursor.nextSibling;
                cursor.remove();
                cursor = next;
            }
            if (found !== cursor) current.insertBefore(found, cursor);
            patchNode(found, wanted);
        }
        cursor = found.nextSibling;
    }

    while (cursor) {
        const next = cursor.nextSibling;
        cursor.remove();
        cursor = next;
    }
}

function patchHtml(container, html) {
    const template = document.createElement("template");
    template.innerHTML = html;
    patchChildren(container, template.content);
}

const importObject = {
    env: {
        _consoleLog: function (ptr, len) {
            console.log(readWasmString(ptr, len));
        },
        _setHtml: function (ptr, len) {
            const html = readWasmString(ptr, len);
            if (html === currentHtml) return;
            currentHtml = html;
            // snapshot browser and wasm scroll state before reconciling. a stable
            // scroll with the same version and wasm offset keeps its browser
            // position; new content or an intentional wasm move uses the offset.
            const scrolls = new Map();
            for (const el of grid.querySelectorAll(".scroll[data-key]")) {
                scrolls.set(el.dataset.key, {
                    id: el.dataset.scrollId,
                    offsetTop: Number(el.dataset.scrollY || 0),
                    offsetLeft: Number(el.dataset.scrollX || 0),
                    top: el.scrollTop,
                    left: el.scrollLeft,
                });
            }
            patchHtml(grid, html);
            for (const el of grid.querySelectorAll(".scroll[data-key]")) {
                const offset = { top: Number(el.dataset.scrollY || 0), left: Number(el.dataset.scrollX || 0) };
                const previous = scrolls.get(el.dataset.key);
                if (previous && previous.id === el.dataset.scrollId) {
                    // per axis: keep the browser position unless the wasm moved it
                    if (!cellWidth || !cellHeight) measureCell();
                    el.scrollTop = previous.offsetTop === offset.top ? previous.top : offset.top * cellHeight;
                    el.scrollLeft = previous.offsetLeft === offset.left ? previous.left : offset.left * cellWidth;
                } else {
                    // a new div (page load or bumped version) takes the wasm offset
                    if (!cellWidth || !cellHeight) measureCell();
                    el.scrollTop = offset.top * cellHeight;
                    el.scrollLeft = offset.left * cellWidth;
                }
            }
        },
        _replaceState: function (ptr, len) {
            const url = readWasmString(ptr, len);
            // passive same-page URL changes. replaceState changes the URL
            // without adding a history entry, so the back button isn't
            // cluttered with unnecessary entries.
            if (window.location.pathname !== url) {
                // keep a narrow detail's entry marked
                history.replaceState(history.state, "", url);
            }
        },
        _pushState: function () {
            // the forward button already landed on one
            if (history.state && history.state.listDetail) return;
            history.pushState({ listDetail: true }, "", window.location.pathname);
        },
        _popState: function () {
            if (history.state && history.state.listDetail) history.back();
        },
        _focusInput: function (id) {
            const target = grid.querySelector(`[data-key="control:${id}"]`);
            if (!target) return;
            if (document.activeElement !== target) target.focus();
            if (target.readOnly) target.select();
        },
        _navigate: function (ptr, len) {
            // a real browser navigation to another top-level page (the wasm
            // can't render it client-side without server data).
            window.location.assign(readWasmString(ptr, len));
        },
        _scrollToFocus: function (id) {
            grid.dataset.focusId = id;
            // bring the focused widget into view within each .scroll div holding
            // it, innermost first. it's several spans (one per row) sharing this
            // id, in top-to-bottom order, so the first gives its top/left edge and
            // the last its bottom.
            const els = focusElements(id);
            if (els.length === 0) return;
            for (let container = els[0].closest(".scroll"); container; container = container.parentElement.closest(".scroll")) {
                const c = container.getBoundingClientRect();
                const first = els[0].getBoundingClientRect();
                const last = els[els.length - 1].getBoundingClientRect();
                const top = first.top - c.top + container.scrollTop;
                const bottom = last.bottom - c.top + container.scrollTop;
                const left = first.left - c.left + container.scrollLeft;
                let right = left;
                for (const el of els) {
                    right = Math.max(right, el.getBoundingClientRect().right - c.left + container.scrollLeft);
                }

                // vertical is the priority axis. keep the viewport in place when it
                // already overlaps a tall widget; otherwise reveal its nearest edge.
                if (bottom - top > container.clientHeight) {
                    if (bottom <= container.scrollTop) {
                        container.scrollTop = bottom - container.clientHeight;
                    } else if (top >= container.scrollTop + container.clientHeight) {
                        container.scrollTop = top;
                    }
                } else if (top < container.scrollTop) {
                    container.scrollTop = top;
                } else if (bottom > container.scrollTop + container.clientHeight) {
                    container.scrollTop = bottom - container.clientHeight;
                }
                // reveal a widget that fits the view's width. a wider one keeps the
                // horizontal position, which only arrow left/right changes.
                if (right - left <= container.clientWidth) {
                    if (left < container.scrollLeft) {
                        container.scrollLeft = left;
                    } else if (right > container.scrollLeft + container.clientWidth) {
                        container.scrollLeft = right - container.clientWidth;
                    }
                }
            }
        },
    },
};

function sendTextInputValue(focusId, value) {
    const bytes = encoder.encode(value);
    const ptr = wasmInstance.exports._alloc(bytes.length);
    // an empty allocation's pointer lies outside the buffer, so a view onto it
    // would throw and leave the wasm holding the old value
    if (bytes.length > 0) {
        new Uint8Array(wasmInstance.exports.memory.buffer, ptr, bytes.length).set(bytes);
    }
    wasmInstance.exports._setTextInputValue(focusId, ptr, bytes.length);
    wasmInstance.exports._tick(minRows(), maxCols());
}

// upload as soon as the file dialog returns, so attaching is one click. the
// file is the whole request body, so its name travels in a header.
document.addEventListener("change", (event) => {
    const t = event.target;
    if (!t || t.tagName !== "INPUT" || t.type !== "file" || !t.dataset.action) return;
    const file = t.files[0];
    if (!file) return;
    fetch(t.dataset.action, {
        method: "POST",
        headers: { "x-attachment-name": encodeURIComponent(file.name) },
        body: file,
    }).then((res) => {
        if (res.ok) window.location.reload();
        else res.text().then((message) => console.error("upload failed:", message));
    });
});

WebAssembly.instantiateStreaming(fetch("/haxy.wasm" + assetQuery), importObject).then(async (result) => {
    wasmInstance = result.instance;

    // wait for the @font-face to load before measuring cell width, otherwise
    // we get the fallback font's metrics.
    if (document.fonts && document.fonts.ready) {
        await document.fonts.ready;
    }

    // the page is embedded as raw json in a script tag.
    // encode to utf-8 bytes and hand it to the wasm.
    const jsonBytes = encoder.encode(pageJson);
    const ptr = wasmInstance.exports._alloc(jsonBytes.length);
    new Uint8Array(wasmInstance.exports.memory.buffer, ptr, jsonBytes.length).set(jsonBytes);
    wasmInstance.exports._init(ptr, jsonBytes.length, minRows(), maxCols());

    document.addEventListener("keydown", (event) => {
        // let the browser handle modifier combos. the TUI only uses unmodified keys,
        // so intercepting these would just break normal browser navigation.
        if (event.altKey || event.ctrlKey || event.metaKey) return;
        // when a form element (text input or submit button) owns focus, the
        // browser handles typing and Tab natively (and Enter on the button
        // submits). we only forward keys into the TUI when focus is elsewhere.
        // exception: arrow up/down on an input unfocuses it and forwards
        // the event so the TUI can move focus between widgets.
        if (document.activeElement) {
            const tag = document.activeElement.tagName;
            const isArrow = event.key === "ArrowUp" || event.key === "ArrowDown" ||
                event.key === "ArrowLeft" || event.key === "ArrowRight";
            // a file picker is an input but behaves like a button: every key
            // but an arrow is native (enter opens its dialog), and an arrow
            // navigates away from it
            if (tag === "INPUT" && document.activeElement.type === "file") {
                if (!isArrow) return;
                document.activeElement.blur();
            } else if (tag === "INPUT" && document.activeElement.readOnly &&
                ["Enter", "ArrowLeft", "ArrowRight"].includes(event.key)) {
                event.preventDefault();
                if (event.key === "Enter") {
                    document.activeElement.select();
                    return;
                }
                wasmInstance.exports._onKeyDown(event.keyCode);
                wasmInstance.exports._tick(minRows(), maxCols());
                return;
            } else if (tag === "INPUT" && event.key === "Enter") {
                // enter in a form's text input never submits it; only the
                // submit button does. a form with no button submits on enter.
                // an input outside a form has no submit button, so the TUI
                // handles its enter instead.
                const form = document.activeElement.form;
                if (form && ![...form.elements].some((element) => element.tagName === "BUTTON")) return;
                event.preventDefault();
                if (!document.activeElement.form) {
                    wasmInstance.exports._onKeyDown(event.keyCode);
                    wasmInstance.exports._tick(minRows(), maxCols());
                }
                return;
            } else if (tag === "INPUT" && !document.activeElement.form && !document.activeElement.readOnly &&
                (event.key === "Tab" && !event.shiftKey ||
                    event.key === "ArrowRight" && caretAtEnd(document.activeElement))) {
                // an input outside a form (a search box) reaches the widgets
                // beside it: Tab, and ArrowRight once the caret is at the end.
                // blurred first, so the next key isn't the input's; the tick
                // refocuses it if the TUI focus stayed.
                event.preventDefault();
                document.activeElement.blur();
                wasmInstance.exports._onKeyDown(event.keyCode);
                wasmInstance.exports._tick(minRows(), maxCols());
                return;
            } else if (tag === "INPUT" && (event.key === "ArrowUp" || event.key === "ArrowDown")) {
                // up/down moves between widgets; left/right stay in the input
                document.activeElement.blur();
            } else if (tag === "BUTTON" && isArrow) {
                // arrows navigate away from a focused submit button
                document.activeElement.blur();
            } else if (tag === "INPUT" || tag === "BUTTON" || tag === "TEXTAREA") {
                // Enter (submit / newline), typing, Tab, and a textarea's
                // arrows — handled natively by the browser
                return;
            }
        }
        if ((event.key === "ArrowUp" || event.key === "ArrowDown") && scrollFocusedWidget(event.key === "ArrowDown")) {
            event.preventDefault();
            return;
        }
        if ((event.key === "PageUp" || event.key === "PageDown") && pageFocusedScroll(event.key === "PageDown")) {
            event.preventDefault();
            return;
        }
        if (["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "PageUp", "PageDown", "Home", "End"].includes(event.key)) {
            event.preventDefault();
        }
        wasmInstance.exports._onKeyDown(event.keyCode);
        wasmInstance.exports._tick(minRows(), maxCols());
    });

    // a popstate from _popState finds the detail already closed and only fixes the url
    window.addEventListener("popstate", (event) => {
        wasmInstance.exports._onPopState(Boolean(event.state && event.state.listDetail));
        wasmInstance.exports._tick(minRows(), maxCols());
    });

    // grid rows are padded to their width, so drop each copied line's trailing blanks
    document.addEventListener("copy", (event) => {
        const text = window.getSelection().toString();
        const trimmed = text.replace(/[ \t]+$/gm, "");
        if (trimmed === text) return;
        event.clipboardData.setData("text/plain", trimmed);
        event.preventDefault();
    });

    // delegated listeners survive cell-layer replacement. the controls
    // themselves are retained inside #grid.
    document.addEventListener("input", (event) => {
        const t = event.target;
        if (!t || (t.tagName !== "INPUT" && t.tagName !== "TEXTAREA") || !t.dataset.focusId) return;
        sendTextInputValue(Number(t.dataset.focusId), t.value);
    });

    document.addEventListener("focusin", (event) => {
        const t = event.target;
        if (!t || !t.dataset || !t.dataset.focusId) return;
        // sync the wasm focus to wherever the browser moved focus
        wasmInstance.exports._setFocus(Number(t.dataset.focusId));
        // keyed controls survive a redraw before click. cell links live in the
        // replaceable backdrop, so their click handler redraws after activation.
        if (nodeKey(t)?.startsWith("control:")) wasmInstance.exports._tick(minRows(), maxCols());
    });

    grid.addEventListener("click", (event) => {
        if (event.target.matches("input[readonly]")) {
            wasmInstance.exports._tick(minRows(), maxCols());
            return;
        }
        // a link inside a cell's text opens in a new tab on its own
        if (event.target.closest("a.cell-link")) return;
        const span = event.target.closest(".clickable");
        if (!span) return;
        // leave modified / non-left clicks (open-in-new-tab, etc.) to the browser
        if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
        // wasm routes the click: an in-page link updates focus and re-renders,
        // a cross-page one calls _navigate. suppress the <a>'s own navigation so
        // an in-page link doesn't also trigger a redundant full page load.
        event.preventDefault();
        const focusId = Number(span.dataset.focusId);
        // the clicked cell within its panel, where wasm finds a page link
        // (wasm truncates the position to whole cells)
        const cells = span.closest(".scroll, .grid-content").querySelector(":scope > .grid-cells").getBoundingClientRect();
        wasmInstance.exports._onMouseClick(focusId, (event.clientX - cells.left) / cellWidth, (event.clientY - cells.top) / cellHeight);
        wasmInstance.exports._tick(minRows(), maxCols());
    });

    let resizeTimer = null;
    window.addEventListener("resize", () => {
        clearTimeout(resizeTimer);
        resizeTimer = setTimeout(() => {
            wasmInstance.exports._tick(minRows(), maxCols());
        }, 100);
    });
});
