(function () {
  try {
    var saved = localStorage.getItem('fensy_color_scheme');
    if (saved === 'light' || saved === 'dark') {
      var meta = document.querySelector('meta[name="color-scheme"]');
      if (meta) meta.setAttribute('content', saved);
    }
  } catch (_) {}
})();
