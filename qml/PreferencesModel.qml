import QtQuick 2.6
import QtCore
import QtMultimedia
import LuneOS.Components 1.0

// Qualified: QtCore has a Settings type of its own, which this file is.
import LunaNext.Common 0.1 as Common
import "DeviceCamera.js" as DeviceCamera

/*
 * The camera's preferences, kept across launches.
 *
 * Mode values (flash, focus, white balance, scene, colour effect, flicker) are
 * the names LuneOS.Camera's DroidCameraFactory uses - the Android camera
 * parameter values - so they bind to it as they are. A value the camera in use
 * does not support is kept and simply not applied; the preferences page only
 * offers what it supports.
 */
Settings {
    id: settings

    enum CaptureMode {
        CaptureStillImage,
        CaptureVideo
    }

    // In the app's own file, as every QML app has (LuneOS.Components' AppFiles).
    location: AppFiles.preferencesFile("org.webosports.app.camera")
    category: "camera"

    property int position: CameraDevice.BackFace
    /* Which HAL camera to use, for phones with more than one on a side
     * (ultra-wide, tele). -1: the HAL's first camera facing that way. */
    property int droidCameraIndex: -1
    property int captureMode: PreferencesModel.CaptureStillImage

    property string flashMode: "auto"
    property bool videoLight: false
    property string focusMode: "continuous"
    property string whiteBalanceMode: "auto"
    property string sceneMode: "auto"
    property string colorTone: "none"
    property string flickerMode: "auto"
    property int isoSpeed: 0
    property real exposureCompensation: 0
    // JPEG quality for photos from the droid camera: 85, 90 (droidcamsrc's own default) or 95.
    property int jpegQuality: 90
    // The shape photos are cut to: "" keeps the whole frame, "4:3" and "1:1"
    // cut the middle out of it. Photos only; a recording is kept whole.
    // Kept as text, as a fraction does not come back from the file exactly.
    property string aspectRatio: ""
    // The same as the long side over the short one, 0 for the whole frame.
    readonly property real photoAspect: aspectRatio === "1:1" ? 1
                                        : aspectRatio === "4:3" ? 4 / 3 : 0
    property bool hdrEnabled: false
    property bool zslEnabled: true

    property int selfTimerDelay: 0
    property bool gridEnabled: false
    property bool playShutterSound: true
    // Either volume key presses the shutter, as on the legacy phones with the
    // webOS Internals patch, instead of changing the volume.
    property bool volumeKeysShutter: false
    property bool gpsEnabled: false
    property bool scanCodes: true

    // Fallback mounting rotation, in degrees relative to the screen's native
    // (primary) orientation, used ONLY when the device tree does not declare a
    // per-sensor "rotation". The real value now comes from the board itself:
    // CameraView reads LuneOS.Camera CameraInfo.rotation(cameraId), the same
    // device-tree property libcamera uses, so devices that declare it (e.g. the
    // PinePhone Pro: rear 270, front 90) are correct with no hardcoding here.
    // The PineTab 2's sensors do not yet carry a DT rotation; they are mounted
    // along the long edge for landscape use, a quarter turn away, hence 270
    // (90 showed the image upside down). Once measured and added to the PT2 DT
    // these fallbacks can go.
    //
    // A device whose camera HAL reports its mounting wrongly sets it in its
    // adaptation instead (DeviceCamera.js, shadowed by luneos-device-config).
    // Measured on the Titan Pocket: its back camera needs 180, the front 0.
    readonly property int backSensorRotation: DeviceCamera.backRotation >= 0
                                              ? DeviceCamera.backRotation
                                              : (Common.Settings.tabletUi ? 270 : 0)
    readonly property int frontSensorRotation: DeviceCamera.frontRotation >= 0
                                               ? DeviceCamera.frontRotation
                                               : (Common.Settings.tabletUi ? 270 : 0)
    // The adaptation's correction alone, 0 when it gives none: what the HAL's
    // own figure for the mounting is out by. A photo or a recording is tagged
    // from the HAL's figure, so it needs the same correction as the viewfinder.
    readonly property int backMountingCorrection: DeviceCamera.backRotation >= 0
                                                  ? DeviceCamera.backRotation : 0
    readonly property int frontMountingCorrection: DeviceCamera.frontRotation >= 0
                                                   ? DeviceCamera.frontRotation : 0

    // The flash and the HAL's HDR merge do not go together: one flash cannot
    // light every frame of a merge, and HALs refuse the combination.
    onFlashModeChanged: if (flashMode === "on") hdrEnabled = false
    onHdrEnabledChanged: if (hdrEnabled && flashMode === "on") flashMode = "off"
}
