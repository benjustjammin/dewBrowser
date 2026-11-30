import Foundation

/// Shows JSON responses pretty-printed, like Chrome and Dia: indented, coloured, with every object and array
/// collapsible (click its first line), and a "Pretty-print" switch back to the raw text. It only acts on pages whose
/// content type is JSON, so it costs nothing elsewhere. Runs in Dew's own script world; the page is built with DOM
/// calls (never as HTML), so nothing in the data can run.
enum JSONViewer {
    static let script = #"""
    (() => {
      const type = (document.contentType || '').toLowerCase();
      if (!(type === 'application/json' || type === 'text/json' || type.endsWith('+json'))) return;
      const raw = document.body ? document.body.innerText : '';
      let data;
      try { data = JSON.parse(raw); } catch (e) { return; }

      const el = (tag, cls, text) => {
        const n = document.createElement(tag);
        if (cls) n.className = cls;
        if (text !== undefined) n.textContent = text;
        return n;
      };
      const style = el('style');
      style.textContent = `
        :root { color-scheme: light dark; --key: #a626a4; --str: #50a14f; --num: #986801; --lit: #0184bc; --mut: #8a8a8e; --bar: #f5f5f7; --line: #e5e5ea; }
        @media (prefers-color-scheme: dark) { :root { --key: #d59ff5; --str: #a6d189; --num: #ef9f76; --lit: #8caaee; --mut: #8e8e93; --bar: #1c1c1e; --line: #38383a; } }
        body { margin: 0; font: 13px/1.55 ui-monospace, SFMono-Regular, Menlo, monospace; }
        .dew-bar { position: sticky; top: 0; display: flex; gap: 14px; align-items: center; padding: 8px 14px;
                   background: var(--bar); border-bottom: 1px solid var(--line); font: 12px -apple-system, sans-serif; z-index: 1; }
        .dew-bar label { display: flex; gap: 6px; align-items: center; cursor: pointer; }
        .dew-bar button { font: inherit; background: none; border: 0; color: inherit; cursor: pointer; padding: 0; opacity: .8; }
        .dew-tree, .dew-raw { padding: 10px 14px 40px; white-space: pre-wrap; word-break: break-word; }
        .dew-tree details { margin-left: 0; }
        .dew-tree details > div { margin-left: 1.6em; border-left: 1px solid var(--line); padding-left: .6em; }
        .dew-tree summary { cursor: pointer; list-style: none; }
        .dew-tree summary::-webkit-details-marker { display: none; }
        .dew-tree summary::before { content: '▾'; display: inline-block; width: 1em; color: var(--mut); }
        .dew-tree details:not([open]) > summary::before { content: '▸'; }
        .dew-tree details:not([open]) > summary .dew-close { display: inline; }
        .dew-close { display: none; }
        .dew-count { color: var(--mut); margin-left: .4em; }
        .dew-leaf { padding-left: 1em; }
        .k { color: var(--key); } .s { color: var(--str); } .n { color: var(--num); } .l { color: var(--lit); } .p { color: var(--mut); }
        .s a { color: inherit; }`;
      document.head.appendChild(style);

      const scalar = (value) => {
        if (typeof value === 'string') {
          const span = el('span', 's');
          if (/^https?:\/\/\S+$/.test(value)) {
            span.append('"'); const a = el('a', '', value); a.href = value; span.append(a, '"');
          } else span.textContent = JSON.stringify(value);
          return span;
        }
        return el('span', typeof value === 'number' ? 'n' : 'l', String(value));
      };
      const keyLabel = (key) => key === null ? [] : [el('span', 'k', JSON.stringify(key)), el('span', 'p', ': ')];
      const node = (key, value, last) => {
        const comma = last ? [] : [el('span', 'p', ',')];
        if (value === null || typeof value !== 'object') {
          const line = el('div', 'dew-leaf'); line.append(...keyLabel(key), scalar(value), ...comma); return line;
        }
        const isArray = Array.isArray(value);
        const entries = isArray ? value.map((v, i) => [null, v]) : Object.entries(value);
        const [open, close] = isArray ? ['[', ']'] : ['{', '}'];
        if (entries.length === 0) {
          const line = el('div', 'dew-leaf'); line.append(...keyLabel(key), el('span', 'p', open + close), ...comma); return line;
        }
        const details = el('details'); details.open = true;
        const summary = el('summary');
        const count = el('span', 'dew-count', isArray ? `${entries.length} item${entries.length === 1 ? '' : 's'}` : `${entries.length} key${entries.length === 1 ? '' : 's'}`);
        const shut = el('span', 'dew-close'); shut.append(el('span', 'p', ' … ' + close), ...comma.map(c => c.cloneNode(true)));
        summary.append(...keyLabel(key), el('span', 'p', open), shut, count);
        const children = el('div');
        entries.forEach(([k, v], i) => children.append(node(k, v, i === entries.length - 1)));
        const end = el('div'); end.append(el('span', 'p', close), ...comma);
        details.append(summary, children, end);
        return details;
      };

      const bar = el('div', 'dew-bar');
      const toggle = el('label'); const box = el('input'); box.type = 'checkbox'; box.checked = true;
      toggle.append(box, 'Pretty-print');
      const all = el('button', '', 'Collapse all');
      const copy = el('button', '', 'Copy');
      bar.append(toggle, all, copy);

      const pretty = el('div', 'dew-tree');
      // Very large documents: indented text only (thousands of collapsible nodes would be slow).
      if (raw.length > 2000000) { pretty.textContent = JSON.stringify(data, null, 2); all.hidden = true; }
      else pretty.append(node(null, data, true));
      const plain = el('div', 'dew-raw', raw); plain.hidden = true;

      box.onchange = () => { pretty.hidden = !box.checked; plain.hidden = box.checked; all.hidden = !box.checked || raw.length > 2000000; };
      let collapsed = false;
      all.onclick = () => {
        collapsed = !collapsed;
        pretty.querySelectorAll('details').forEach((d, i) => { d.open = !collapsed || i === 0; });
        all.textContent = collapsed ? 'Expand all' : 'Collapse all';
      };
      copy.onclick = async () => {
        try { await navigator.clipboard.writeText(box.checked ? JSON.stringify(data, null, 2) : raw); copy.textContent = 'Copied'; }
        catch (e) { copy.textContent = 'Couldn’t copy'; }
        setTimeout(() => { copy.textContent = 'Copy'; }, 1200);
      };
      document.body.replaceChildren(bar, pretty, plain);
    })();
    """#
}
