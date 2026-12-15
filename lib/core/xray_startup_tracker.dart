/// Tracks whether an Xray DISCONNECTED status is stale or follows a real start.
/// The plugin can emit a cached DISCONNECTED tick just after startV2Ray is called;
/// only a DISCONNECTED observed after CONNECTING is a startup failure.
class XrayStartupTracker {
  bool _starting = false;
  bool _sawConnecting = false;

  void begin() {
    _starting = true;
    _sawConnecting = false;
  }

  bool accept(String state) {
    switch (state) {
      case 'CONNECTING':
        _sawConnecting = true;
        return true;
      case 'CONNECTED':
        _sawConnecting = true;
        _starting = false;
        return true;
      case 'DISCONNECTED':
        if (_starting && !_sawConnecting) return false;
        _starting = false;
        _sawConnecting = false;
        return true;
      default:
        return true;
    }
  }

  void reset() {
    _starting = false;
    _sawConnecting = false;
  }
}
