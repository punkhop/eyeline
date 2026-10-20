// Eyeline for Google Meet — keeps the other person's video at full quality while you work in another
// tab or app. Meet lowers their stream (down to 320x180) and shrinks the call into its floating window
// as soon as its tab is out of sight; Eyeline shows them the whole time, so Meet is told the tab is
// always in view. Meet's floating window is kept closed for the same reason (it also opens on purpose
// while you share your screen); Eyeline is your view of the other person.
(() => {
  const always = (name, value) =>
    Object.defineProperty(Document.prototype, name, { configurable: true, get: () => value });
  always('visibilityState', 'visible');
  always('webkitVisibilityState', 'visible');
  always('hidden', false);
  always('webkitHidden', false);
  Document.prototype.hasFocus = () => true;
  if (window.DocumentPictureInPicture) {
    DocumentPictureInPicture.prototype.requestWindow = () =>
      Promise.reject(new DOMException('Eyeline keeps the call in its tab', 'NotAllowedError'));
  }
})();
