// The session page's script: hand the tab's nonce to the server component
// as its `csrf-token`, then give it its route, so Lustre's client runtime
// opens the socket with the nonce in its query. The runtime reads the token
// when `route` is set, so the order is load-bearing. A tab with no nonce
// opens nothing; the shell's own paragraph, which shows while the component
// has no session, says to run loom ui again (`web_view/page.waiting_notice`).
// The item is `web_view/page.nonce_item` and this page's key, which the script
// takes from its own address, so each page the tab has visited keeps its own
// nonce and Back returns to one that still connects.
//
// It also applies the reader's saved theme, before the first paint. The
// shell reads the same item when it connects (`web_client/layout_rule`), but
// the page's first document holds only the server component, so the shell
// does not exist until the socket has opened and the first render has come
// back, and a reader who chose the other theme than the system's would see the
// system's for that whole time on every load. This script already runs before
// the shell and before paint, so the one read lives here. It sets `data-theme`
// to one of two fixed words and never to the stored text, and the shell owns
// every later change. The item name is `layout_rule.theme_key`, and
// `scripts/web_client_js_check.sh` fails if the two differ.
(function () {
  try {
    var theme = localStorage.getItem("loom.theme.v1");
    if (theme === "light" || theme === "dark") {
      document.documentElement.setAttribute("data-theme", theme);
    }
  } catch (e) { /* blocked storage: the page follows the system */ }
})();

(function () {
  var view = document.querySelector("lustre-server-component");
  if (!view) { return; }
  var keyed = /^\/ui\/p\/([A-Za-z0-9_-]+)\//.exec(location.pathname);
  if (!keyed) { return; }
  var nonce = null;
  try {
    nonce = sessionStorage.getItem("loom-page-nonce." + keyed[1]);
  } catch (e) { nonce = null; }
  if (!nonce) { return; }
  // The fallback paragraph is not drawn once the component has rendered its
  // shell, but it stays in the light DOM, where `textContent` and extraction
  // tools read it as a false disconnect. Remove it when the component mounts;
  // a component that never mounts keeps it, which is the paragraph's job.
  view.addEventListener("lustre:mount", function () {
    var waiting = view.querySelector("loom-waiting");
    if (waiting) { waiting.remove(); }
  }, { once: true });
  keepPlace(view);
  view.setAttribute("csrf-token", nonce);
  view.setAttribute("route", location.pathname + "/ws");

  // A phone drops the socket whenever its browser goes to the background.
  // Lustre's runtime opens it again, but the server starts the component
  // afresh, on the home, with empty boxes. So while the socket is down the
  // page says so, and after it is back this presses the same controls the
  // reader had pressed (the project, the tab, the thread) and puts the typed
  // text back. It sends nothing a press or a keystroke would not send, and
  // it keeps the words it needs in memory only, never in storage.
  function keepPlace(view) {
    var place = null;
    var banner = null;
    var one = function (selector, inside) {
      return view.shadowRoot && view.shadowRoot.querySelector(selector, inside);
    };
    var words = function (selector) {
      var found = one(selector);
      return found ? found.textContent : "";
    };
    var value = function (selector) {
      var found = one(selector);
      return found ? found.value : "";
    };
    // The one control of this kind whose words are these, or none: a place
    // two controls could mean is not guessed at.
    var only = function (selector, wanted, within) {
      var found = Array.prototype.filter.call(
        view.shadowRoot.querySelectorAll(selector),
        function (each) {
          var named = within ? each.querySelector(within) : each;
          return named && named.textContent === wanted;
        }
      );
      return found.length === 1 ? found[0] : null;
    };
    var type = function (selector, text) {
      var found = one(selector);
      if (!found || !text) { return; }
      found.value = text;
      found.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
    };
    // Waits for the server's next render to hold what a step needs.
    var when = function (find, then, tries) {
      var found = find();
      if (found) { then(found); return; }
      if (tries > 0) {
        setTimeout(function () { when(find, then, tries - 1); }, 200);
      }
    };
    var restore = function (kept) {
      if (!kept.project) { return; }
      var find = function () {
        return only("button.project-row-open", kept.project, ".project-row-name") ||
          only("button.rail-project", kept.project, ".nm");
      };
      when(find, function (row) {
        row.click();
        when(function () { return only("button.project-tab", kept.tab); }, function (tab) {
          tab.click();
          type(".pchat textarea", kept.draft);
          if (!kept.thread) { return; }
          when(function () { return only("button.thread", kept.thread, ".thread-title"); }, function (thread) {
            thread.click();
            when(function () { return one(".ticket-question textarea"); }, function () {
              type(".ticket-question textarea", kept.answer);
            }, 25);
          }, 25);
        }, 25);
      }, 50);
    };

    view.addEventListener("lustre:close", function () {
      // A failed retry closes again with the first loss still unrestored.
      if (!place) {
        var tab = one(".project-tab-current");
        var title = words(".project-side-ticket .inbox-title");
        place = {
          project: words(".project-name"),
          tab: tab ? tab.textContent : "",
          thread: title.split(" \u00b7 ")[0],
          draft: value(".pchat textarea"),
          answer: value(".ticket-question textarea")
        };
      }
      if (!banner) {
        banner = document.createElement("p");
        banner.className = "reconnecting";
        banner.setAttribute("role", "status");
        banner.textContent = "Reconnecting\u2026";
        document.body.appendChild(banner);
      }
    });
    view.addEventListener("lustre:mount", function () {
      if (banner) { banner.remove(); banner = null; }
      if (place) {
        var kept = place;
        place = null;
        restore(kept);
      }
    });
  }
})();
