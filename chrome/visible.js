// Eyeline for Google Meet — keeps the other person's video at full quality while you work in another
// tab or app. Meet lowers their stream (down to 320x180) and shrinks the call into its floating window
// as soon as its tab is out of sight; Eyeline shows them the whole time, so Meet is told the tab is
// always in view.
(() => {
  const always = (name, value) =>
    Object.defineProperty(Document.prototype, name, { configurable: true, get: () => value });
  always('visibilityState', 'visible');
  always('webkitVisibilityState', 'visible');
  always('hidden', false);
  always('webkitHidden', false);
  Document.prototype.hasFocus = () => true;
})();
