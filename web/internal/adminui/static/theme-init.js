(function () {
  try {
    var saved = localStorage.getItem('fensy_color_scheme');
    var meta = document.querySelector('meta[name="color-scheme"]');
    if (meta) {
      meta.setAttribute('content', saved === 'light' || saved === 'dark' ? saved : 'dark');
    }
  } catch (_) {}
})();
