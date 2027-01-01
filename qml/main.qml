import QtQuick
import QtQuick.Controls
import QtQuick.Controls.LuneOS 2.0
import QtMultimedia
import Eos.Window 0.1

import LuneOS.Service 1.0
import LuneOS.System 1.0
import LuneOS.Camera 1.0
import CameraApp 0.1

import "components"
import "prefs"

WebOSWindow {
    id: root

    visible: true

    width: 600
    height: 800

    color: "black"

    PreferencesModel {
        id: preferences
    }

    // Opened to read a code ({"scan": true}): codes are read for the rest of
    // this run even with "Read QR codes and barcodes" off.
    property bool scanRequested: false

    LunaService {
        id: lunaService
        name: "org.webosports.app.camera"
        onInitialized: {
            root.busReady = true;
            root.updateLocationRequest();
        }
    }

    /* The status bar's app menu draws nothing itself: it relaunches the app
     * with "palm-command": "open-app-menu" and the app puts up its own
     * menu. LaunchParams reads that off qml-runner's window launchParams. */
    LaunchParams {
        window: root
        onAppMenuRequested: appMenu.popup(0, 0)
        onCommand: (name) => {
            if (name === "clear-view")
                root.showClearView();
        }
        onLaunched: function(params) {
            if (isCommand(params))
                return;
            if (params.capture !== undefined)
                root.startCapture(params.capture);
            else
                root.endCapture();
            if (params.scan === true)
                root.startScan();
        }
    }

    /* Another app wants a photo (CaptureRequest): photos only, in the mode
     * it was in, kept or taken again, and then back to that app. What the
     * camera was set to - photo or video - is what it is set to after. */
    property bool quitWhenDone: true
    property int modeBeforeCapture: -1

    CaptureRequest {
        id: captureRequest
        objectName: "captureRequest"

        onSendBack: (appId, params) => {
            root.endCapture();
            var leave = function() { if (root.quitWhenDone) Qt.quit(); };
            launcher.launch(appId, params, leave, function(error) {
                console.warn("Could not go back to " + appId + ": " + error);
                leave();
            });
        }
        onDiscard: (path) => {
            if (!fileOperations.remove(path))
                console.warn("could not delete the photo taken again: " + path);
            captureOverlayItem.setLastCapturedImage("");
        }
    }

    FileOperations {
        id: fileOperations
        objectName: "fileOperations"
    }

    function startCapture(capture) {
        if (!captureRequest.start(capture))
            return;
        if (modeBeforeCapture < 0)
            modeBeforeCapture = preferences.captureMode;
        preferences.captureMode = PreferencesModel.CaptureStillImage;
        preferencesPage.open = false;
    }

    function endCapture() {
        captureRequest.drop();
        if (modeBeforeCapture >= 0)
            preferences.captureMode = modeBeforeCapture;
        modeBeforeCapture = -1;
    }

    /* The back gesture arrives as Escape (LunaNext.Common's EventType).
     * Only while a photo is taken for another app: the preferences close,
     * the photo is taken again, and then the camera gives up and goes back. */
    Shortcut {
        sequence: "Esc"
        enabled: captureRequest.active
        onActivated: {
            if (preferencesPage.open)
                preferencesPage.open = false;
            else
                captureRequest.back();
        }
    }

    /* The volume keys press the shutter, where the preferences say so,
     * while the viewfinder is what is shown: not under the preferences, the
     * photo taken for another app or the camera switch notice. The shell takes
     * the volume keys for itself unless the window in front asks for them
     * with the window property "LuneOS_volumeKeys" (luna-next-cardshell's
     * CardsArea); a shell without that keeps them, and the keys go on
     * changing the volume. A key held down takes one photo, not a burst. */
    readonly property bool volumeKeysShutter: preferences.volumeKeysShutter
                                              && captureOverlayItem.visible
                                              && !captureRequest.reviewing
                                              && Qt.application.state === Qt.ApplicationActive
    onVolumeKeysShutterChanged: setWindowProperty("LuneOS_volumeKeys", volumeKeysShutter ? "true" : "false")
    Component.onCompleted: {
        setWindowProperty("LuneOS_volumeKeys", volumeKeysShutter ? "true" : "false");
        setWindowProperty("LuneOS_clearView", clearViewState);
    }
    Shortcut {
        objectName: "volumeKeysShortcut"
        sequences: ["Volume Up", "Volume Down"]
        enabled: root.volumeKeysShutter
        autoRepeat: false
        onActivated: captureOverlayItem.shutterPressed()
    }

    /* Circle Search takes a picture of the screen to search in it, and over
     * the viewfinder that should be what the camera sees and nothing else.
     * The window property "LuneOS_clearView" tells the shell what it can have:
     * "ready" while the viewfinder is what is shown. The shell then sends the
     * palm-command "clear-view", the controls go, and the property turns
     * "clear" once a frame without them is on its way to the screen. They come
     * back by themselves: by then the shell has its picture, or gave up. */
    property bool clearView: false
    property int clearViewFrames: 0
    /* Not with the app menu out: it is drawn over the viewfinder and would be
     * in the picture. */
    readonly property bool viewfinderShown: captureOverlayItem.visible && !captureRequest.reviewing
                                            && !appMenu.visible
    readonly property string clearViewState: !viewfinderShown ? ""
                                             : clearView && clearViewFrames === 0 ? "clear" : "ready"
    onClearViewStateChanged: setWindowProperty("LuneOS_clearView", clearViewState)

    function showClearView() {
        if (!viewfinderShown)
            return;
        // Two: the first one swapped may have been drawn before the change.
        clearViewFrames = 2;
        clearView = true;
        clearViewTimer.restart();
        root.update();
    }
    onFrameSwapped: {
        if (clearViewFrames > 0) {
            --clearViewFrames;
            root.update();
        }
    }
    Timer {
        id: clearViewTimer
        interval: 1000
        onTriggered: root.clearView = false
    }

    /* Another app wants a code read, an Authenticator a site's QR code: the
     * back camera, taking photos, whatever was used last. Like the Front /
     * Back button, this is kept for next time. A two-step verification
     * code then goes straight to the app that handles it (see codeFound);
     * the Authenticator asks before it adds anything. */
    function startScan() {
        preferences.position = CameraDevice.BackFace;
        preferences.captureMode = PreferencesModel.CaptureStillImage;
        preferencesPage.open = false;
        scanRequested = true;
    }

    Menu {
        id: appMenu
        objectName: "appMenu"
        // The app menu is the dark one that drops out of the corner.
        LuneOSMenu.appMenuStyle: true

        MenuItem {
            text: qsTr("Preferences")
            onTriggered: preferencesPage.open = true
        }
        MenuItem {
            text: qsTr("Photos & Videos")
            onTriggered: root.openPhotos()
        }
    }

    // Needs "application.launcher" and, for open, "appmanager.management"
    // in sysbus/org.webosports.app.camera.perm.json.
    AppLauncher {
        id: launcher
        clientName: "org.webosports.app.camera"
    }

    function openPhotos() {
        launcher.launch("org.webosports.app.photos", null, undefined,
                        function(error) { console.warn("Could not open Photos: " + error); });
    }

    // The OSE application manager has no "open"; AppLauncher sends it to the
    // one that does, which hands the URL to whatever handles it.
    function openUrl(url) {
        launcher.open(url, undefined,
                      function(error) { console.warn("Could not open " + url + ": " + error); });
    }

    /* Where the phone is, for geotags. Only asked while tagging is on and the
     * app is in front, and a fix older than two minutes is not used: a stale
     * position would tag a photo with somewhere it was not taken.
     *
     * Asked of the location service directly, on the app's own bus name, and
     * not through Qt Positioning: the LuneOS position plugin connects to the
     * bus without a name, so the hub gives it none of the app's permissions
     * and refuses getLocationUpdates. */
    property var locationCall: null
    property var lastFix: null
    property bool busReady: false
    readonly property bool wantLocation: preferences.gpsEnabled
                                         && Qt.application.state === Qt.ApplicationActive
    onWantLocationChanged: updateLocationRequest()

    function updateLocationRequest() {
        if (wantLocation && busReady && !locationCall) {
            locationCall = lunaService.subscribe("luna://com.webos.service.location/getLocationUpdates",
                                                 JSON.stringify({ subscribe: true }),
                                                 handleLocation, handleLocationError);
        } else if (!wantLocation && locationCall) {
            locationCall.cancel();
            locationCall = null;
        }
    }
    function handleLocation(message) {
        var response = JSON.parse(message.payload);
        if (response.returnValue === false) {
            // "Location source is off" and the like; the request has ended.
            console.warn("No location for geotags: " + (response.errorText || message.payload));
            locationCall = null;
            return;
        }
        var fix = fixFrom(response);
        if (fix)
            lastFix = fix;
    }
    /* A fix usable for a geotag from a location service reply, or null. Not
     * one: no position, the 0, 0 the Q25's service has answered with while it
     * had no fix at all, and anything less precise than 500 m or of unknown
     * precision (beaconDB's fallback from the IP address is 25 km). */
    readonly property real geotagAccuracyLimit: 500
    function fixFrom(response) {
        if (response.latitude === undefined || response.longitude === undefined)
            return null;
        if (response.latitude === 0 && response.longitude === 0)
            return null;
        if (!(response.horizAccuracy > 0 && response.horizAccuracy <= geotagAccuracyLimit))
            return null;
        return {
            latitude: response.latitude,
            longitude: response.longitude,
            // A network fix has no altitude: the service then says -1 for both the
            // altitude and its accuracy, which would be written as 1 m below the sea.
            altitude: (response.altitude !== undefined && response.vertAccuracy > 0) ? response.altitude : NaN,
            time: response.timestamp !== undefined ? response.timestamp : Date.now()
        };
    }
    // A request that ended (location switched off, the service restarted) is
    // made again while tagging is wanted, so switching location on in the
    // system settings is picked up without restarting the camera.
    Timer {
        interval: 30000
        repeat: true
        running: root.wantLocation && root.busReady && !root.locationCall
        onTriggered: root.updateLocationRequest()
    }
    /* Standing still, the service sends no new position and does not look
     * again on its own, so the one it sent goes past two minutes while the
     * camera is still open (seen on the Pixel 3a: a fix at 10:20:15, a photo
     * at 10:23:53 untagged). Ask anew every minute while the camera is in
     * front with tagging on: one WiFi scan and one lookup. */
    Timer {
        interval: 60000
        repeat: true
        running: root.wantLocation && root.busReady && !!root.locationCall
        onTriggered: {
            root.locationCall.cancel();
            root.locationCall = null;
            root.updateLocationRequest();
        }
    }
    function handleLocationError(error) {
        console.warn("Location request failed: " + JSON.stringify(error));
        locationCall = null;
    }
    function currentLocation() {
        if (!preferences.gpsEnabled || !lastFix)
            return null;
        if (Date.now() - lastFix.time > 2 * 60 * 1000)
            return null;
        return lastFix;
    }

    /* Once saved, a photo is turned (EXIF Orientation), tagged with where it
     * was taken and, where the camera could not zoom itself, cropped; the
     * thumbnail follows when that is done. */
    ImageTools {
        id: imageTools
        objectName: "imageTools"
        onFinished: (path, ok, error) => {
            if (!ok)
                console.warn("could not finish " + path + ": " + error);
            captureOverlayItem.setLastCapturedImage(path);
            captureRequest.photoReady(path);
        }
    }
    function photoTaken(path) {
        if (!/\.jpe?g$/i.test(path)) {
            captureOverlayItem.setLastCapturedImage(path);
            return;
        }
        var options = { rotation: cameraViewItem.recordingRotation };
        if (cameraViewItem.useDroidCamera && DroidCameraFactory.controlsReady)
            options.exposureBias = DroidCameraFactory.appliedExposureCompensation();
        if (!cameraViewItem.halZoom && cameraViewItem.zoomFactor > 1.001)
            options.zoom = cameraViewItem.zoomFactor;
        if (preferences.photoAspect >= 1)
            options.aspect = preferences.photoAspect;

        var done = false;
        function finish(where) {
            if (done)
                return;
            done = true;
            if (where) {
                options.latitude = where.latitude;
                options.longitude = where.longitude;
                if (!isNaN(where.altitude))
                    options.altitude = where.altitude;
            }
            imageTools.process(path, options);
        }

        /* A photo for another app is not tagged with where it was taken:
         * it is about to be sent to someone, and a chat app passes the
         * file on as it is. */
        if (captureRequest.active) {
            finish(null);
            return;
        }
        var where = currentLocation();
        if (where || !preferences.gpsEnabled || !busReady) {
            finish(where);
            return;
        }
        /* The subscription only reports a position when it changes; standing
         * still, the last one it sent goes past two minutes while the service
         * keeps confirming it. Ask for that, as fresh as the service has it,
         * and finish the photo with or without it - in 3 s at the latest. */
        lunaService.call("luna://com.webos.service.location/getCachedPosition",
                         JSON.stringify({ maximumAge: 2 * 60 * 1000 }),
                         function (message) {
                             var fix = fixFrom(JSON.parse(message.payload));
                             if (fix)
                                 lastFix = fix;
                             finish(currentLocation());
                         },
                         function (error) { finish(null); });
        var fallback = Qt.createQmlObject("import QtQuick; Timer { interval: 3000; running: true }", root);
        fallback.triggered.connect(function () { finish(null); fallback.destroy(); });
    }

    CameraView {
        id: cameraViewItem
        objectName: "cameraView"

        anchors.fill: parent
        prefs: preferences
        scanRequested: root.scanRequested
        clearView: root.clearView

        onCaptureDone: (filepath) => root.photoTaken(filepath)
        onCodeDetected: (text, format) => root.codeFound(text, format)
    }

    /* Asked to scan, an otpauth:// or otpauth-migration:// code is the one
     * wanted: handed over at once, and the request is done. Any other
     * code, or the camera opened for itself, gets the banner, which waits
     * for Open or Import - a code that happens to be in view while taking
     * photos does not pull anyone into another app. */
    property string lastHandedOver: ""
    function codeFound(text, format) {
        if (scanRequested && /^otpauth(-migration)?:/i.test(text)) {
            scanRequested = false;
            lastHandedOver = text;
            openUrl(text);
            return;
        }
        captureOverlayItem.showCode(text, format);
    }

    CaptureOverlay {
        id: captureOverlayItem
        objectName: "captureOverlay"

        anchors.fill: parent
        /* Nothing to drive while the camera is off, and a shutter button
         * showing through the notice just looks broken. */
        visible: !killSwitchNotice.blocked && !preferencesPage.open
        // Not visible: the volume keys and a running self timer go by that.
        opacity: root.clearView ? 0 : 1
        // And not to be pressed where nothing is shown.
        enabled: !root.clearView

        captureSession: cameraViewItem.captureSessionItem
        cameraView: cameraViewItem
        prefs: preferences

        forAnotherApp: captureRequest.active

        onGalleryButtonClicked: root.openPhotos()
        onSettingsButtonClicked: preferencesPage.open = true
        onCodeOpenRequested: (url) => root.openUrl(url)
    }

    /* The preferences scene slides up over the viewfinder. */
    PreferencesPage {
        id: preferencesPage
        objectName: "preferencesPage"

        property bool open: false

        width: parent.width
        height: parent.height
        /* How far it is slid away, 0 to 1. This is what is animated, and not
         * y: the window gets its size after the page is made, and a y that
         * animates would slide the page out from 0 to the new height - the
         * preferences showing for a moment as the camera opens. */
        property real slidAway: open ? 0 : 1
        Behavior on slidAway { NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
        y: slidAway * parent.height
        visible: slidAway < 1

        prefs: preferences
        onClosed: open = false
    }

    CaptureReview {
        objectName: "captureReview"
        anchors.fill: parent
        path: captureRequest.reviewing ? captureRequest.photo : ""
        onRetake: captureRequest.retake()
        onAccept: captureRequest.accept()
    }

    /* Last, so it covers the viewfinder and the capture controls alike. */
    KillSwitchNotice {
        id: killSwitchNotice
        objectName: "killSwitchNotice"

        /* Keep covering the viewfinder until frames are actually flowing, so
         * the notice hands straight over to "starting" instead of uncovering a
         * black rectangle. Covers the wait for the hardware too, which is the
         * longer half of it. */
        preparing: hardwarePending || cameraViewItem.previewStarting

        /* The HAL is stopped while the switch is on and the camera source does
         * not survive it, so ask for a fresh one once it is released - but only
         * once the service says the hardware is actually ready. Attaching while
         * it is not blocks inside the HAL and freezes the UI, so waiting is
         * what keeps the "starting" spinner moving. */
        onBlockedChanged: reopenWhenReady()
        onHardwarePendingChanged: reopenWhenReady()

        function reopenWhenReady() {
            if (!blocked && !hardwarePending)
                cameraViewItem.reopenCamera();
        }
    }
}
