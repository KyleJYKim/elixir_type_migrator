"use strict";

// The page calls the same JSON API as everyone else: POST /migrate.
// All server text is inserted with textContent, never as HTML.

const EXAMPLES = [
  "@spec parse(String.t(), keyword()) :: {:ok, map()} | {:error, atom()}",
  "@type id :: pos_integer()\n@type user :: %{id: id(), name: binary(), admin: boolean()}\n\n" +
    "@spec fetch(id()) :: {:ok, user()} | :not_found",
  "@spec handle(request, timeout()) :: response\n" +
    "      when request: {:get, binary()} | {:put, binary(), term()}",
  "@spec to_int(integer()) :: integer()\n@spec to_int(binary()) :: integer() | :error",
  "@spec map_values(map(), (term() -> term())) :: map()",
];

const MAX = 4000;
const $ = (id) => document.getElementById(id);

const spec = $("spec");
const button = $("translate");
const counter = $("counter");

function show(id, visible) {
  $(id).hidden = !visible;
}

function updateCounter() {
  counter.textContent = `${spec.value.length} / ${MAX}`;
}

// Light highlighting of the translation, built from text nodes only.
const TOKEN = /(@assert_type_form)|(\b(?:or|and|not)\b)|(\bdynamic\(\))|(:"(?:[^"\\]|\\.)*"|:[A-Za-z_][\w@]*[?!]?)|([(){}[\],]|->|=>)/g;
const CLASSES = [null, "tok-attr", "tok-kw", "tok-dyn", "tok-atom", "tok-punct"];

function highlight(el, text) {
  el.replaceChildren();
  let last = 0;
  for (const m of text.matchAll(TOKEN)) {
    if (m.index > last) el.append(text.slice(last, m.index));
    const group = m.findIndex((g, i) => i > 0 && g !== undefined);
    const span = document.createElement("span");
    span.className = CLASSES[group];
    span.textContent = m[0];
    el.append(span);
    last = m.index + m[0].length;
  }
  if (last < text.length) el.append(text.slice(last));
}

function showError(message) {
  show("empty", false);
  show("result", false);
  $("error").textContent = message;
  show("error", true);
}

function showResult(item, ms) {
  show("empty", false);
  show("error", false);
  highlight($("translation"), item.translation);
  $("translation").dataset.raw = item.translation;

  const list = $("unresolved");
  list.replaceChildren();
  for (const name of item.unresolved) {
    const li = document.createElement("li");
    li.textContent = name;
    list.append(li);
  }
  show("unresolved-block", item.unresolved.length > 0);
  show("all-resolved", item.unresolved.length === 0);
  show("result", true);
  $("meta").textContent = `translated in ${ms} ms`;
}

async function translate() {
  const text = spec.value.trim();
  if (text === "") {
    showError("Enter a @spec to translate.");
    return;
  }

  button.disabled = true;
  button.textContent = "Translating…";
  $("meta").textContent = "";

  try {
    const res = await fetch("/migrate", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ items: [{ id: "ui", spec: text }] }),
    });
    const body = await res.json().catch(() => ({}));

    if (res.status === 429) {
      const wait = res.headers.get("retry-after");
      showError(`Too many requests. Try again in ${wait || "a few"} seconds.`);
    } else if (!res.ok) {
      showError(body.error || `The service answered ${res.status}.`);
    } else {
      const item = body.items[0];
      if (item.error) showError(item.error);
      else showResult(item, item.latency_ms);
    }
  } catch (_) {
    showError("Could not reach the service. Check your connection and try again.");
  } finally {
    button.disabled = false;
    button.textContent = "Translate";
  }
}

async function copy() {
  const raw = $("translation").dataset.raw || "";
  try {
    await navigator.clipboard.writeText(raw);
    $("copy").textContent = "Copied";
  } catch (_) {
    $("copy").textContent = "Select and copy";
  }
  setTimeout(() => ($("copy").textContent = "Copy"), 1500);
}

async function loadVersion() {
  try {
    const res = await fetch("/health");
    const body = await res.json();
    $("version").textContent = `elixir_type_migrator ${body.translator_version}`;
  } catch (_) {
    // The footer keeps its default text.
  }
}

document.addEventListener("DOMContentLoaded", () => {
  if (/Mac|iPhone|iPad/.test(navigator.platform)) $("mod-key").textContent = "⌘";

  for (const chip of document.querySelectorAll("[data-example]")) {
    chip.addEventListener("click", () => {
      spec.value = EXAMPLES[Number(chip.dataset.example)];
      updateCounter();
      translate();
    });
  }

  button.addEventListener("click", translate);
  $("copy").addEventListener("click", copy);
  spec.addEventListener("input", updateCounter);
  spec.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      translate();
    }
  });

  updateCounter();
  loadVersion();
});
