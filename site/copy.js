// Copies a command to the clipboard. The button is hidden in the markup and shown only here, so a
// browser without JavaScript or without clipboard access shows no button that does nothing.
(function () {
  "use strict";
  if (!navigator.clipboard || !navigator.clipboard.writeText) { return; }
  document.querySelectorAll("button[data-copy]").forEach(function (button) {
    var source = document.getElementById(button.getAttribute("data-copy"));
    var status = button.parentNode.querySelector(".copy-status");
    if (!source) { return; }
    var label = button.textContent;
    var timer = null;
    button.hidden = false;
    button.addEventListener("click", function () {
      navigator.clipboard.writeText(source.textContent.trim()).then(function () {
        button.textContent = "Copied";
        if (status) { status.textContent = "Command copied to the clipboard."; }
      }, function () {
        if (status) { status.textContent = "Copying failed. Select the command and copy it by hand."; }
      }).then(function () {
        clearTimeout(timer);
        timer = setTimeout(function () {
          button.textContent = label;
          if (status) { status.textContent = ""; }
        }, 2500);
      });
    });
  });
})();
