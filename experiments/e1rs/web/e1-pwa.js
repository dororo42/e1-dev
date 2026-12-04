/* Register the E1 PWA shell.  The service worker is served by e1rs, so the
   original ShuffleDrummer webroot stays untouched. */
(function () {
  "use strict";
  if (!("serviceWorker" in navigator)) return;
  window.addEventListener("load", function () {
    navigator.serviceWorker.register("/sw.js", { scope: "/" }).catch(function (e) {
      try { console.warn("E1 PWA registration failed", e); } catch (_) {}
    });
  });
  // A short, non-blocking offline banner.  Full offline operation is not
  // promised; the service worker only keeps the shell and last visited page.
  function banner(text) {
    var id = "e1-offline-banner";
    if (document.getElementById(id)) return;
    var d = document.createElement("div");
    d.id = id;
    d.textContent = text;
    d.style.cssText =
      "position:fixed;left:8px;right:8px;bottom:8px;z-index:2147483647;" +
      "padding:8px 10px;border-radius:6px;background:#3a2424;color:#ffd9d9;" +
      "font:12px/1.4 sans-serif;text-align:center;box-shadow:0 2px 10px #0008";
    document.body.appendChild(d);
    setTimeout(function () { d.remove(); }, 6000);
  }
  window.addEventListener("offline", function () { banner("E1 连接已断开，正在显示缓存内容"); });
  window.addEventListener("online", function () { banner("E1 连接已恢复"); });
})();
