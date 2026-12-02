{{flutter_js}}
{{flutter_build_config}}

// Serve CanvasKit from this origin instead of gstatic.com.
//
// Without this, the app renders a blank white page on any machine whose DNS
// resolves gstatic.com to an IPv6 address the browser cannot reach: the
// engine bootstrap hangs, main() is never called, and no error is logged.
// The files in web/canvaskit/ match the engine revision this app builds with
// (Flutter 3.38.9, engine 587c18f873).
const swVersion = {{flutter_service_worker_version}};
_flutter.loader.load({
  config: {
    canvasKitBaseUrl: "canvaskit/",
  },
  ...(swVersion !== null
    ? {
        serviceWorkerSettings: {
          serviceWorkerVersion: swVersion,
        },
      }
    : {}),
});
