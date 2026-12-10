// Setup tabs (WAI-ARIA tabs pattern). Without JavaScript every panel is shown in order.
(function () {
  var tablist = document.querySelector('[role="tablist"]');
  if (!tablist) return;
  var tabs = Array.prototype.slice.call(tablist.querySelectorAll('[role="tab"]'));

  function select(tab, focus) {
    tabs.forEach(function (t) {
      var on = t === tab;
      t.setAttribute("aria-selected", on ? "true" : "false");
      t.tabIndex = on ? 0 : -1;
      document.getElementById(t.getAttribute("aria-controls")).hidden = !on;
    });
    if (focus) tab.focus();
  }

  tabs.forEach(function (tab, i) {
    tab.addEventListener("click", function () { select(tab, false); });
    tab.addEventListener("keydown", function (e) {
      var next = null;
      if (e.key === "ArrowRight") next = tabs[(i + 1) % tabs.length];
      else if (e.key === "ArrowLeft") next = tabs[(i - 1 + tabs.length) % tabs.length];
      else if (e.key === "Home") next = tabs[0];
      else if (e.key === "End") next = tabs[tabs.length - 1];
      if (next) { e.preventDefault(); select(next, true); }
    });
  });

  // Deep links such as #setup-wifi open the matching tab; links inside the page that
  // point at a panel (for example "as described in the USB tab") switch to it too.
  function fromHash() {
    var id = decodeURIComponent(location.hash.slice(1));
    var tab = tabs.filter(function (t) { return t.getAttribute("aria-controls") === id; })[0];
    if (tab) {
      select(tab, false);
      document.getElementById("connect").scrollIntoView();
    }
  }
  window.addEventListener("hashchange", fromHash);
  fromHash();
})();
