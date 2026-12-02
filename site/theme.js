// Light and dark appearance. Without a choice the page follows the system. A choice made with the switch
// is kept in local storage, in the entry "maintenance-agent-theme", and nowhere else.
// Loaded in the head without "defer", so the choice applies before the page is painted.
(function () {
  "use strict";
  var key = "maintenance-agent-theme";
  var root = document.documentElement;

  function stored() {
    try {
      var value = window.localStorage.getItem(key);
      return value === "light" || value === "dark" ? value : null;
    } catch (error) {
      return null;
    }
  }

  function current() {
    return root.getAttribute("data-theme") ||
      (window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
  }

  var choice = stored();
  if (choice) { root.setAttribute("data-theme", choice); }

  document.addEventListener("DOMContentLoaded", function () {
    var button = document.getElementById("theme-switch");
    if (!button) { return; }

    function label() {
      var text = current() === "dark" ? "Switch to light appearance" : "Switch to dark appearance";
      button.setAttribute("aria-label", text);
      button.setAttribute("title", text);
    }

    button.hidden = false;
    label();
    button.addEventListener("click", function () {
      var next = current() === "dark" ? "light" : "dark";
      root.setAttribute("data-theme", next);
      try { window.localStorage.setItem(key, next); } catch (error) { /* the choice lasts for this page */ }
      label();
    });
    // While nothing is chosen the page follows the system, and so does the label.
    window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", label);
  });
})();
