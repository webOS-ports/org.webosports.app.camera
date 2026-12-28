import QtQuick 2.6
import QtQuick.Window 2.2
import QtMultimedia
import QtSensors

import LunaNext.Common 0.1

import CameraApp 0.1
import LuneOS.Camera 1.0
import LuneOS.Service 1.0
import "components"
import LuneOS.System 1.0

Item {
    id: cameraViewRoot

    signal imageCaptured(variant preview);
    signal captureDone(string filepath);
    signal galleryButtonClicked();
    /* A QR code or barcode came into view (see BarcodeScanner below). */
    signal codeDetected(string text, string format);

    property PreferencesModel prefs;
    // Codes are read even with prefs.scanCodes off (opened to scan one).
    property bool scanRequested: false
    // Only what the camera sees: no shade, grid or focus mark on it.
    property bool clearView: false
    readonly property var captureSessionItem: captureSessionLoader.item

    // Zoom. On Halium the HAL zooms (DroidCameraFactory.zoom), so the preview,
    // the still and the recording are all cropped by the camera itself.
    // Qt's gstreamer camera backend never implements setZoomFactor() -
    // QPlatformCamera's default is a no-op and the gstreamer plugin does not
    // override it - so on the libcamera path the zoom is applied to the
    // viewfinder, and CaptureOverlay crops the saved still to match.
    property real zoomFactor: 1.0
    readonly property real minimumZoomFactor: 1.0
    readonly property bool halZoom: useDroidCamera && DroidCameraFactory.maximumZoom > 1.0
    readonly property real maximumZoomFactor: halZoom ? DroidCameraFactory.maximumZoom : 8.0
    // How much the viewfinder itself is scaled: none when the HAL zooms.
    readonly property real viewfinderScale: halZoom ? 1.0 : zoomFactor

    // Viewfinder rotation. The frame arrives the way the sensor scans it,
    // and the shell rotates the whole screen with the device: luna-
    // surfacemanager sets the wl_output transform, which Qt reports as
    // Screen.orientation. Undo that rotation here, then add the sensor's
    // own mounting rotation, so the preview stays upright in every
    // orientation. The front sensor is mirrored, as a mirror would be.
    // The window is the ground truth for what the shell did: when it rotates
    // the card it resizes the surface, and when rotation is locked it does
    // not - even though the compositor keeps reporting the sensor's
    // orientation through wl_output. So take portrait/landscape from the
    // window's own shape and use Screen.orientation only to tell the two
    // directions of each apart.
    readonly property bool windowIsPortrait: height >= width
    readonly property bool primaryIsPortrait:
        Screen.primaryOrientation === Qt.PortraitOrientation ||
        Screen.primaryOrientation === Qt.InvertedPortraitOrientation
    // The compositor does not always update wl_output when the shell turns
    // a card (on the PineTab 2 it keeps reporting portrait), so the direction
    // within the window's family comes from the orientation sensor itself -
    // the same one the shell rotates by.
    OrientationSensor {
        id: orientationSensor
        active: true
        onReadingChanged: console.warn("orientation sensor reading " + reading.orientation)
        onActiveChanged: console.warn("orientation sensor active=" + active + " backend=" + identifier
                                      + " connected=" + connectedToBackend + " error=" + error)
        Component.onCompleted: console.warn("orientation sensor backends: " + QmlSensors.sensorTypes()
                                            + " chosen=" + identifier + " connected=" + connectedToBackend)
    }
    readonly property int deviceRotation: {
        var o = orientationSensor.reading ? orientationSensor.reading.orientation : 0;
        switch (o) {
        case OrientationReading.TopUp:    return 0;
        case OrientationReading.TopDown:  return 180;
        case OrientationReading.LeftUp:   return 90;
        case OrientationReading.RightUp:  return 270;
        default:                          return -1;   // face up/down or unknown
        }
    }
    property int lastDeviceRotation: 0
    onDeviceRotationChanged: if (deviceRotation >= 0) lastDeviceRotation = deviceRotation
    // On a square screen (the Q25's 720x720) the shell turns the card with the device but the
    // window keeps its shape, so the shape cannot tell a turned card from an unturned one. There
    // the shell's own rule decides: it follows the orientation sensor, unless the user locked
    // the rotation, which the "rotationLock" preference holds as the locked angle (400 when
    // unlocked; see luna-next-cardshell's OrientationHelper).
    readonly property bool squareScreen: Math.abs(Screen.width - Screen.height)
                                         < 0.05 * Math.max(Screen.width, Screen.height)
    property int shellRotationLock: 400
    SystemPreferences {
        clientName: "org.webosports.app.camera"
        keys: ["rotationLock"]
        // Only a number is an angle. Anything else (a false from an older
        // store) is no lock: the int took it as 0, locked upright.
        onChanged: (key, value) => cameraViewRoot.shellRotationLock =
                   typeof value === "number" ? value : 400
        onError: (message) => console.warn("rotationLock preference: " + message)
    }
    readonly property int screenRotation: {
        if (squareScreen) {
            var locked = shellRotationLock >= 0 && shellRotationLock < 360;
            return locked ? shellRotationLock : lastDeviceRotation;
        }
        var windowIsQuarterTurn = (windowIsPortrait !== primaryIsPortrait);
        var candidates = windowIsQuarterTurn ? [ 90, 270 ] : [ 0, 180 ];
        if (candidates.indexOf(lastDeviceRotation) >= 0)
            return lastDeviceRotation;
        var reported = Screen.angleBetween(Screen.primaryOrientation, Screen.orientation);
        if (candidates.indexOf(reported) >= 0)
            return reported;
        return candidates[0];
    }
    // CameraInfo looks the sensor up by its device-tree path. Qt's
    // QCameraDevice.id is only a numeric index here; the device-tree path
    // (e.g. "/base/i2c@ff110000/camera@36") is carried in the description.
    readonly property string activeCameraId: {
        var cam = cameraLoader.item;
        if (!cam || !cam.cameraDevice)
            return "";
        var d = cam.cameraDevice.description ? "" + cam.cameraDevice.description : "";
        if (d.indexOf("/") === 0)
            return d;
        // Fall back to the id if the description is not a path.
        return cam.cameraDevice.id ? "" + cam.cameraDevice.id : "";
    }
    // How the active sensor is mounted, in degrees. Prefer what the board
    // declares in its device tree (LuneOS.Camera CameraInfo reads the sensor's
    // "rotation" property, the same value libcamera uses) - correct on every
    // device with no per-app, per-form-factor hardcoding. Only when the device
    // tree declares none (e.g. the PineTab 2, whose rotation has not been added
    // to its DT yet) fall back to the measured default in PreferencesModel.
    readonly property int sensorRotation: {
        if (!prefs)
            return 0;
        var dt = activeCameraId ? CameraInfo.rotation(activeCameraId) : -1;
        if (dt >= 0)
            // The device tree gives the sensor's mounting as a clockwise angle
            // (the libcamera/V4L2 convention); the viewfinder rotates the other
            // way, so negate it. Measured on the PinePhone Pro: applying the raw
            // 270/90 left both previews 180 deg out.
            return (360 - dt) % 360;
        return activePosition === CameraDevice.FrontFace ? prefs.frontSensorRotation
                                                         : prefs.backSensorRotation;
    }
    // Measured on the PineTab 2: the screen's rotation adds to the sensor's
    // (subtracting it turned the landscape preview the wrong way).
    // A mirrored (front) preview inverts the sense of screen rotation: with the
    // same '+screenRotation' as the back camera, portrait is right but each
    // 90 deg turn lands 180 deg out. So subtract the screen rotation when the
    // active camera is mirrored.
    readonly property int viewfinderRotation: {
        var s = (activePosition === CameraDevice.FrontFace) ? -screenRotation
                                                            : screenRotation;
        return ((sensorRotation + s) % 360 + 360) % 360;
    }
    // How far the frames arrive turned already, clockwise. gst-droid tags its viewfinder with the
    // HAL camera's mounting ("rotate-90" for most back cameras), and Qt turns every frame by that
    // tag before VideoOutput adds its orientation on top; seen on the Pixel 3a, whose 90 degree
    // back camera shows upright in portrait with a viewfinderRotation of 0.
    readonly property int frameRotation: {
        if (!useDroidCamera)
            return 0;
        for (var i = 0; i < droidCameras.length; ++i) {
            if (droidCameras[i].index === droidCameraDevice)
                return droidCameras[i].orientation;
        }
        return 0;
    }
    // The whole turn from the frame as the sensor delivers it to the screen, counter-clockwise.
    readonly property int displayRotation: ((viewfinderRotation - frameRotation) % 360 + 360) % 360
    // How far a player has to turn a recording, clockwise, to show it the way the viewfinder
    // does. VideoOutput's orientation turns counter-clockwise (measured on the HP TouchPad: an
    // orientation of 270 shows upright what a 90 degree clockwise turn of the recorded frame
    // does), and it mirrors after rotating, so the unmirrored recording of the front camera
    // needs the same turn.
    // With gst-droid the HAL gives the camera's mounting, so use Android's own rule, which is
    // about how the device is held and so does not depend on whether the shell turned the card:
    // the back camera's mounting plus the device's turn, the front camera's minus it. Measured on
    // the Q25: front camera held right side up, the other rule tagged the photo upside down.
    // Where the HAL gives the mounting wrongly the adaptation corrects it, and the viewfinder
    // turns by that correction counter-clockwise, so take it off here. Measured on the Titan
    // Pocket: its back camera is corrected by 180, and without this its photos were tagged
    // upside down while the viewfinder was right.
    readonly property int recordingRotation: {
        if (!useDroidCamera)
            return (360 - displayRotation) % 360;
        var front = activePosition === CameraDevice.FrontFace;
        var mounting = frameRotation - (!prefs ? 0 : front ? prefs.frontMountingCorrection
                                                           : prefs.backMountingCorrection);
        var turn = front ? mounting - lastDeviceRotation : mounting + lastDeviceRotation;
        return (turn % 360 + 360) % 360;
    }
    onViewfinderRotationChanged: console.warn("viewfinder rotation " + viewfinderRotation
        + " (window " + (windowIsPortrait ? "portrait" : "landscape")
        + ", device " + lastDeviceRotation + ", wl_output " + Screen.orientation
        + " -> " + screenRotation + ", sensor " + sensorRotation + ")")

    // How many real cameras there are - the Front/Back switcher is pointless
    // with one. Counted the same way pickCameraDevice() filters.
    //
    // On Halium ask DroidCameraFactory, not MediaDevices. The cameras are
    // behind the Android HAL and QtMultimedia enumerates none of them, so
    // videoInputs is empty and this used to evaluate to 0 - which hid the
    // Front/Back switcher on exactly the devices that have two cameras.
    // Settings still switched, because that writes prefs.position directly
    // and never consulted this.
    readonly property int cameraCount: {
        if (useDroidCamera)
            return DroidCameraFactory.cameraCount;

        var devices = mediaDevicesLoader.item;
        if (!devices || !devices.videoInputs)
            return 0;
        var n = 0;
        for (var i = 0; i < devices.videoInputs.length; ++i) {
            if (isRealCamera(devices.videoInputs[i]))
                ++n;
        }
        return n > 0 ? n : devices.videoInputs.length;
    }

    // Which side the camera in use actually faces: what the backend says
    // when it knows (libcamera passes the sensor's location through), else
    // the switcher's choice. With a single camera the switcher must not
    // decide this, or "Back" merely un-mirrors the front camera.
    readonly property int activePosition: {
        var cam = cameraLoader.item;
        if (cam && cam.cameraDevice && cam.cameraDevice.position !== CameraDevice.UnspecifiedPosition)
            return cam.cameraDevice.position;
        return prefs ? prefs.position : CameraDevice.UnspecifiedPosition;
    }

    // See CpuBoost: the PineTab 2 resets on CPU frequency changes under the
    // software ISP's load, so the frequency is pinned while a camera runs.
    CpuBoost {
        active: cameraLoader.item ? cameraLoader.item.active : false
    }

    function setZoomFactor(value) {
        zoomFactor = Math.max(minimumZoomFactor,
                              Math.min(maximumZoomFactor, value));
    }

    /* The droid camera's controls follow the preferences. DroidCameraFactory
     * keeps what it is given until the camera has opened and applies it then,
     * and leaves out what the camera in use does not support. */
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "flashMode"
              value: prefs.captureMode === PreferencesModel.CaptureVideo ? "off" : prefs.flashMode }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "torch"
              value: prefs.captureMode === PreferencesModel.CaptureVideo && prefs.videoLight }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "focusMode"; value: prefs.focusMode }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "whiteBalanceMode"; value: prefs.whiteBalanceMode }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "sceneMode"; value: prefs.sceneMode }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "colorTone"; value: prefs.colorTone }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "flickerMode"; value: prefs.flickerMode }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "isoSpeed"; value: prefs.isoSpeed }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "exposureCompensation"; value: prefs.exposureCompensation }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "jpegQuality"; value: prefs.jpegQuality }
    // A saved exposure between two of the camera's steps (a third of an EV was
    // the slider's step before it knew the camera's) goes to the nearest one,
    // so what the slider shows is what the camera applies.
    Connections {
        target: useDroidCamera ? DroidCameraFactory : null
        function onControlsChanged() {
            var f = DroidCameraFactory;
            var step = f.exposureCompensationStep;
            if (!f.controlsReady || !(step > 0) || !prefs)
                return;
            var snapped = Math.round(prefs.exposureCompensation / step) * step;
            snapped = Math.max(f.minimumExposureCompensation, Math.min(f.maximumExposureCompensation, snapped));
            if (Math.abs(snapped - prefs.exposureCompensation) > 1e-6)
                prefs.exposureCompensation = snapped;
        }
    }
    // The HAL's HDR merge is for stills.
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "hdrEnabled"
              value: prefs.hdrEnabled && prefs.captureMode === PreferencesModel.CaptureStillImage }
    Binding { when: useDroidCamera; target: DroidCameraFactory; property: "zslEnabled"; value: prefs.zslEnabled }
    Binding { when: halZoom; target: DroidCameraFactory; property: "zoom"; value: cameraViewRoot.zoomFactor }

    /* Tap-to-focus. Where the reticle sits, in this item's coordinates: bound
     * to the middle of the view until a tap puts it somewhere, and bound to
     * the middle again by centreFocusPoint(). */
    property point focusPoint: Qt.point(width / 2, height / 2)
    readonly property bool tapToFocus: useDroidCamera && DroidCameraFactory.controlsReady
                                       && (DroidCameraFactory.focusAreasSupported
                                           || DroidCameraFactory.supportedFocusModes.indexOf("auto") >= 0)

    function focusAt(x, y) {
        if (!tapToFocus)
            return;
        var source = videoOutputView.sourceRect;
        var p = CameraGeometry.viewToFrame(Qt.point(x, y), Qt.size(width, height),
                                           Qt.size(source.width, source.height),
                                           displayRotation,
                                           activePosition === CameraDevice.FrontFace,
                                           viewfinderScale);
        if (p.x < 0)
            return; // on a letterbox bar
        focusPoint = Qt.point(x, y);
        DroidCameraFactory.focusAt(p.x, p.y);
    }

    function centreFocusPoint() {
        focusPoint = Qt.binding(() => Qt.point(width / 2, height / 2));
    }

    function resetFocus() {
        centreFocusPoint();
        if (useDroidCamera)
            DroidCameraFactory.resetFocus();
    }

    BarcodeScanner {
        videoSink: videoOutputView.videoSink
        active: (prefs.scanCodes || cameraViewRoot.scanRequested)
                && prefs.captureMode === PreferencesModel.CaptureStillImage
                && cameraViewRoot.visible && !cameraViewRoot.previewStarting
        onDecoded: (text, format) => cameraViewRoot.codeDetected(text, format)
    }

    // On Halium devices the cameras sit behind the Android HAL and are not
    // enumerable through MediaDevices; gst-droid's droidcamsrc is the way in.
    property bool useDroidCamera: DroidCameraFactory.available
    // Android convention: device 0 = back camera, 1 = front. The Front/Back
    // switcher writes prefs.position, so follow it here; the
    // onDroidCameraDeviceChanged handler below recreates the source.
    // The HAL camera to open: the one picked in the preferences when it faces
    // the side asked for, else the HAL's first camera on that side. Phones
    // with an ultra-wide or tele list more than one camera per side.
    readonly property var droidCameras: useDroidCamera ? DroidCameraFactory.cameras() : []
    readonly property int droidCameraDevice: {
        if (!prefs)
            return 0;
        var facing = prefs.position === CameraDevice.FrontFace ? "front" : "back";
        var first = -1;
        for (var i = 0; i < droidCameras.length; ++i) {
            if (droidCameras[i].facing !== facing)
                continue;
            if (droidCameras[i].index === prefs.droidCameraIndex)
                return prefs.droidCameraIndex;
            if (first < 0)
                first = droidCameras[i].index;
        }
        if (first >= 0)
            return first;
        // A HAL that lists nothing (or no camera on that side): Android's convention.
        return prefs.position === CameraDevice.FrontFace ? 1 : 0;
    }

    // The cameras on the side currently shown (same facing), in HAL order, for
    // the lens selector: a phone with a wide + tele (or ultra-wide) on one side
    // lists more than one here, and CaptureOverlay offers a button to cycle
    // them. Empty off the droid path (libcamera has no second-sensor concept
    // wired up here yet).
    readonly property var sameSideDroidCameras: {
        if (!useDroidCamera || !prefs)
            return [];
        var facing = activePosition === CameraDevice.FrontFace ? "front" : "back";
        var list = [];
        for (var i = 0; i < droidCameras.length; ++i) {
            if (droidCameras[i].facing === facing)
                list.push(droidCameras[i]);
        }
        return list;
    }

    // Switch to the next camera on the current side, wrapping round. Writing
    // prefs.droidCameraIndex is all it takes: droidCameraDevice picks it up and
    // onDroidCameraDeviceChanged re-opens the sensor. The front/back switch is
    // unchanged, so this only moves within the side already shown.
    function cycleDroidCamera() {
        var list = sameSideDroidCameras;
        if (!prefs || list.length < 2)
            return;
        var cur = droidCameraDevice;
        var pos = 0;
        for (var i = 0; i < list.length; ++i) {
            if (list[i].index === cur) {
                pos = i;
                break;
            }
        }
        prefs.droidCameraIndex = list[(pos + 1) % list.length].index;
    }

    // QVideoFrameFormat::PixelFormat is not reachable from QML in Qt 6.12 -
    // VideoFrameFormat, CameraFormat and QVideoFrameFormat are all undefined
    // here - so the values we need are spelled out. Best first. Format_Y8 (24)
    // and Format_Y16 (25) are greyscale and deliberately absent.
    // YUV420P (I420) first, and NV12 deliberately last.
    //
    // Measured on a PinePhone Pro: I420 negotiates and renders a correct,
    // full-colour viewfinder. NV12 does not - it fails negotiation and the
    // preview falls back to a greyscale image tiled two or three times across
    // the screen, which is what this same app did before any of this was
    // touched. The semi-planar layouts are therefore ranked below the planar
    // ones here, which is the opposite of what one would normally expect.
    // Ranking here is by how Qt's GStreamer backend IMPORTS the buffer, not by
    // anything the camera does. libcamerasrc hands Qt dmabuf memory, and Qt's
    // dmabuf import (qgstvideobuffer.cpp, mapFromDmaBuffer) handles the layouts
    // very differently. Measured on this device against a neutral scene that
    // libcamera itself renders as R=74.7 G=72.9 B=74.1:
    //
    //   GRAY8  1 plane   -> correct, but greyscale by definition
    //   I420   3 planes  -> converts, but green: R=67.0 G=115.2 B=60.9
    //   YUYV   1 packed  -> catastrophic: blue channel identically 0
    //
    // YUYV is the worst of the three and must never be picked: Qt maps it to
    // DRM_FORMAT_YUYV, which yields a YUV EGLImage that has to be sampled with
    // samplerExternalOES, yet Qt binds a plain sampler2D (externalOes: false in
    // its own log). The result is the raw planes painted straight into RGB.
    // I420 is the least broken of the colour layouts, so it leads.
    readonly property var preferredPixelFormats: [
        // A libcamera camera driven by the software ISP - the PineTab2 - hands
        // out nothing but packed RGB, already debayered, one plane, and it
        // imports cleanly. Take those first when they are on offer.
        6,  // Format_BGRX8888
        10, // Format_RGBX8888
        4,  // Format_BGRA8888
        9,  // Format_RGBA8888
        13, // Format_YUV420P (I420) - converts; still a green cast, see above
        15, // Format_YV12    - same planar layout, U/V swapped
        14, // Format_YUV422P
        19, // Format_NV21
        18, // Format_NV12
        17  // Format_YUYV    - LAST: packed YUV import is broken here
    ]

    // Not every sensor mode sees the whole scene. The PineTab2's OV5648 reads
    // the full array subsampled for some sizes and takes a centre crop for
    // others:
    //
    //   2592x1944  full readout   100% of the width
    //   1600x1200  centre crop     62%
    //   1920x1080  centre crop     74%
    //   1280x960   subsampled     100%
    //   1280x720   subsampled     100%
    //    640x480   subsampled     101%
    //
    // so even 1080p would crop a third of the field of view away. Cap the
    // viewfinder at the largest mode that still reads the whole array; there
    // is nothing to gain from running the ISP at full resolution to fill it.
    readonly property size maxPreviewResolution: Qt.size(1280, 960)

    // Neither the app's old videoFormats[0] nor Qt's own findBestCameraFormat()
    // yields a colour format here. libcamerasrc reports maxFrameRate = 0 for
    // every format, which flattens Qt's 1st, 2nd and 5th ranking criteria to a
    // tie; cameraPixelFormatScore() is a virtual returning 0 that only the
    // Darwin backend overrides, so the 4th ties too; and every pixel format
    // reaches the same maximum resolution, so the 3rd ties as well. With all
    // criteria equal std::max returns the first element, and libcamera
    // enumerates Format_Y8 first - hence a greyscale viewfinder either way.
    function pickCameraFormat(device) {
        if (!device)
            return undefined;

        var formats = device.videoFormats;
        if (!formats || formats.length === 0)
            return undefined;

        var best = null;
        var bestRank = -1;
        var bestArea = -1;

        for (var i = 0; i < formats.length; ++i) {
            var format = formats[i];
            var rank = preferredPixelFormats.indexOf(format.pixelFormat);
            if (rank < 0)
                continue;

            var width = format.resolution.width;
            var height = format.resolution.height;
            if (width > maxPreviewResolution.width || height > maxPreviewResolution.height)
                continue;

            var area = width * height;
            if (area > bestArea || (area === bestArea && rank < bestRank)) {
                best = format;
                bestArea = area;
                bestRank = rank;
            }
        }

        return best;
    }

    // Qt's libcamera backend enumerates the ISP's own /dev/video nodes
    // alongside the real sensors - six inputs on the PinePhone Pro, four of
    // them "rkisp1" entries whose largest format is 32x16 - and marks none of
    // them default, so defaultVideoInput is no use for choosing a side. Skip
    // the ISP nodes and match on position.
    function isRealCamera(device) {
        var description = device.description;
        return !description || !/rkcif|rockchip-cif|rkisp|vicap/i.test(description);
    }

    function pickCameraDevice(mediaDevices, position) {
        if (!mediaDevices)
            return undefined;

        var inputs = mediaDevices.videoInputs;
        if (!inputs || inputs.length === 0)
            return undefined;
        for (var k = 0; k < inputs.length; ++k)
            console.warn("video input " + k + ": '" + inputs[k].description + "' id=" + inputs[k].id
                        + " position=" + inputs[k].position + " real=" + isRealCamera(inputs[k]));

        // Qt lists the kernel's own capture nodes next to the real cameras:
        // four "rkisp1" entries on the PinePhone Pro, four "rockchip-cif" ones
        // on the PineTab2. They are the raw end of the pipeline, they advertise
        // nothing but the driver's 64x64 - 8192x8192 stepwise range, and
        // picking one negotiates a 64x64 buffer that v4l2src then fails to
        // allocate - a black viewfinder and "Failed to allocate required
        // memory" from gst_v4l2src_decide_allocation().
        //
        // The raw nodes are named after their driver; everything else is a
        // real camera (libcamera names its cameras "Internal front camera" or
        // by device tree path). Fall back to the whole list only if nothing
        // is left.
        var cameras = [];
        for (var i = 0; i < inputs.length; ++i) {
            if (isRealCamera(inputs[i]))
                cameras.push(inputs[i]);
        }
        if (cameras.length === 0)
            cameras = inputs;

        // Use the backend's own answer whenever it gives one.
        for (var j = 0; j < cameras.length; ++j) {
            if (cameras[j].position === position)
                return cameras[j];
        }

        // Otherwise fall back to enumeration order. libcamera does know which
        // sensor is which - cam -l names them "Internal front camera" and
        // "Internal back camera" - but Qt 6.12 does not carry that through.
        // On the PinePhone Pro the order is front (camera@36) then back
        // (camera@1a).
        if (cameras.length > 1)
            return position === CameraDevice.FrontFace ? cameras[0] : cameras[1];

        return cameras[0];
    }

    /* The HAL camera the session's source was made for, -1 for none. As the
     * app starts, Component.onCompleted and onDroidCameraDeviceChanged (the
     * binding settles as the preferences arrive) ask for the same camera one
     * after the other. Opening it again closed the preview that had just come
     * up and paid another HAL open: three opens and 5.6 s from launch to a
     * steady viewfinder on a Unihertz Q25, against one open and 1.1 s. */
    property int __attachedDroidCamera: -1

    function attachDroidCamera() {
        // Release the previous camera before opening the other sensor:
        // some HALs will not run both simultaneously.
        var sess = captureSessionLoader.item;
        if (!sess)
            return;
        if (__attachedDroidCamera === droidCameraDevice)
            return;
        if (sess.nativeVideoSource)
            sess.nativeVideoSource.stop();
        __attachedDroidCamera = -1;
        var source = DroidCameraFactory.createVideoSource(droidCameraDevice);
        if (source) {
            __attachedDroidCamera = droidCameraDevice;
            sess.camera = null;
            sess.nativeVideoSource = source;
            source.start();
        }
    }

    Component.onCompleted: {
        if (useDroidCamera)
            attachDroidCamera();
    }

    /*
     * Re-open the camera after the HAL has been taken away and given back.
     *
     * The privacy switch stops camerahalserver, and the source the app was
     * using does not survive that, so something has to ask for a new one.
     * One attachDroidCamera() is normally enough.
     *
     * The retry is deliberately conditioned on frames actually arriving, not
     * on a timer alone. Re-attaching blindly is not free: each attach tears
     * down the source the previous one just built and pays another HAL
     * startup, so a preview that was already coming up gets interrupted -
     * measured on device at 4.4 fps through a blind retry storm against
     * 11 fps for a single attach, which looks like a camera that takes for
     * ever and then shows one frame.
     */
    property int __previewFrames: 0

    /* True from the moment a reopen is asked for until frames are actually
     * flowing again, so the UI can say the camera is starting rather than
     * leaving the user in front of a black rectangle wondering whether the
     * switch did anything. The camera hardware is powered down while the
     * switch is on, so the HAL has to re-probe the sensor on release and that
     * is not quick - measured well past the point where a user assumes it is
     * broken. */
    readonly property bool previewStarting: __reopening
    property bool __reopening: false
    property double __reopenDeadline: 0

    Connections {
        // videoSink is null until the scene graph has built the VideoOutput,
        // so the handler cannot be matched against a target yet at creation.
        ignoreUnknownSignals: true
        target: videoOutputView.videoSink
        function onVideoFrameChanged(frame) {
            cameraViewRoot.__previewFrames++;
            /* Clear the starting state here rather than on the retry timer's
             * next tick: the picture is on screen the moment frames arrive, and
             * waiting for the tick left the overlay covering a working
             * viewfinder for up to another 1.5s. */
            if (cameraViewRoot.__reopening && cameraViewRoot.__previewFrames > 2) {
                droidReopenTimer.stop();
                cameraViewRoot.__reopening = false;
            }
        }
    }

    function __rebuildSession() {
        // A new session has no source: the next attach opens the camera again.
        __attachedDroidCamera = -1;
        captureSessionLoader.sourceComponent = null;
        captureSessionLoader.sourceComponent = captureSessionComponent;
    }

    function reopenCamera() {
        __reopening = true;
        __reopenDeadline = Date.now() + 20000;
        __previewFrames = 0;
        /* Deliberately not attaching here. Attaching is synchronous and blocks
         * the main thread for as long as the HAL takes to come up - seconds,
         * while the sensor powers back up after the privacy switch - so doing
         * it in this call would freeze the UI before it had painted a single
         * frame of the "starting" state, and the spinner would only turn up
         * once the camera was practically ready. One event loop turn is enough
         * to get it on screen first. */
        reopenPaintTimer.restart();
    }

    Timer {
        id: reopenPaintTimer
        /* One paint is all this needs, and the compositor renders a frame about
         * every 9ms when idle (measured), so 100ms is many frames of margin and
         * invisible against the seconds the HAL itself takes. */
        interval: 100
        onTriggered: {
            cameraViewRoot.__restartPreview();
            droidReopenTimer.restart();
        }
    }

    function __restartPreview() {
        if (useDroidCamera) {
            __rebuildSession();
            attachDroidCamera();
        } else if (cameraLoader.item) {
            cameraLoader.item.active = false;
            cameraLoader.item.active = true;
        }
    }

    Timer {
        id: droidReopenTimer
        interval: 1500
        repeat: true
        onTriggered: {
            // Frames are coming in - the preview is live, leave it alone.
            if (cameraViewRoot.__previewFrames > 2) {
                stop();
                cameraViewRoot.__reopening = false;
                return;
            }
            /* Bounded by a deadline rather than by a number of attempts: how
             * long the HAL needs is a property of the hardware, not of how
             * many times we have asked, and a fixed three attempts gave up
             * while the sensor was still powering up. */
            if (Date.now() > cameraViewRoot.__reopenDeadline) {
                stop();
                cameraViewRoot.__reopening = false;
                console.warn("camera did not come back after the privacy switch was released");
                return;
            }
            cameraViewRoot.__previewFrames = 0;
            cameraViewRoot.__restartPreview();
        }
    }

    Connections {
        target: DroidCameraFactory
        enabled: cameraViewRoot.useDroidCamera
        function onImageSaved(path) {
            cameraViewRoot.captureDone(path);
        }
        function onImageCaptureError(message) {
            console.warn("droid capture failed: " + message);
        }
        function onVideoSaved(path) {
            cameraViewRoot.captureDone(path);
        }
        function onVideoCaptureError(message) {
            console.warn("droid recording failed: " + message);
        }
    }

    onDroidCameraDeviceChanged: {
        // Another camera: its own zoom range, and the old focus point means nothing.
        centreFocusPoint();
        setZoomFactor(1.0);
        if (useDroidCamera)
            attachDroidCamera();
    }

    // Only instantiated off the droid path: enumerating video inputs makes
    // Qt's GStreamer backend start a v4l2 device monitor that probes every
    // /dev/video node in-process. On QCOM those are the camera HAL's own
    // CSL kernel nodes, and probing them corrupts the vendor HAL's session
    // - CamX then fails startPreview with a kernel-level sensor-acquire
    // error. droidcamsrc is not enumerable anyway.
    Loader {
        id: mediaDevicesLoader
        active: !cameraViewRoot.useDroidCamera
        sourceComponent: MediaDevices {}
    }

    // The V4L2 camera is only instantiated off the droid path: even
    // constructing a QCamera makes the backend enumerate video devices,
    // which starts the v4l2 monitor (see mediaDevicesLoader above).
    Loader {
        id: cameraLoader
        active: !cameraViewRoot.useDroidCamera
        sourceComponent: Camera {
            id: camera

            // Follow the Front/Back switcher. defaultVideoInput cannot do this:
            // it is a single fixed device, so the switcher had nothing to act
            // on. pickCameraDevice() matches on QCameraDevice::position, which
            // Qt now reports for libcamera devices (it maps the sensor's
            // api.libcamera.Location property), and falls back to enumeration
            // order if a backend ever leaves the position unspecified.
            cameraDevice: cameraViewRoot.pickCameraDevice(mediaDevicesLoader.item,
                                                          prefs.position)

            // Deliberately NOT a cameraFormat binding. Assigning the format
            // while the Camera is being constructed runs QGstreamerCamera's
            // updateCamera() before camerabin has been parented into a
            // GstPipeline, so its getPipeline() returns null:
            //
            //   QGstElement::getPipeline failed for element: videoConvert
            //
            // and the READY/PLAYING bracketing around the unlink - set caps -
            // relink dance is skipped. libcamerasrc then negotiates mid-change
            // and gives up with
            //
            //   gst_libcamera_src_task_enter(): streaming stopped,
            //   reason not-negotiated (-4)
            //
            // Greyscale survives that because it is a single plane; every
            // colour format does not. Applying the format once the camera is
            // active means the bin is in a pipeline and the state bracketing
            // actually happens.
            property bool cameraFormatApplied: false

            function applyPreferredFormat() {
                if (!active || cameraFormatApplied)
                    return;

                var format = cameraViewRoot.pickCameraFormat(cameraDevice);
                if (!format) {
                    console.warn("no colour camera format available; leaving Qt's default");
                    return;
                }

                cameraFormatApplied = true;
                console.warn("applying camera format pf=" + format.pixelFormat
                             + " " + format.resolution.width + "x" + format.resolution.height);
                camera.cameraFormat = format;
            }

            // Qt now ranks pixel formats itself and opens the camera in
            // colour, so the format only needs correcting if it somehow still
            // comes up monochrome. Re-assigning cameraFormat tears the camera
            // down and rebuilds it, and doing that on top of a sensor switch
            // reconfigures the pipeline three times in about a second, which
            // it does not survive - so only do it when it is actually needed.
            onActiveChanged: {
                if (active)
                    Qt.callLater(camera.applyPreferredFormatIfMono);
            }

            onCameraDeviceChanged: {
                cameraFormatApplied = false;
                cameraViewRoot.setZoomFactor(1.0);
            }

            function applyPreferredFormatIfMono() {
                if (!active || cameraFormatApplied)
                    return;

                var current = camera.cameraFormat;
                var mono = !current || current.pixelFormat === 24 /* Y8 */
                                    || current.pixelFormat === 25 /* Y16 */;

                // Colour alone is not enough of a test. Qt's default is
                // whatever libcamera enumerates first, which on the PineTab2 is
                // the sensor's smallest mode - 640x480, four times subsampled -
                // stretched over the whole viewfinder. Take our pick whenever
                // it is sharper than what we were handed.
                var wanted = cameraViewRoot.pickCameraFormat(cameraDevice);
                var coarse = wanted && current
                             && (wanted.resolution.width * wanted.resolution.height)
                                > (current.resolution.width * current.resolution.height);

                if (!mono && !coarse) {
                    cameraFormatApplied = true; // good enough, leave it alone
                    return;
                }

                applyPreferredFormat();
            }

            flashMode: prefs.captureMode === PreferencesModel.CaptureVideo ? Camera.FlashOff
                     : prefs.flashMode === "on" ? Camera.FlashOn
                     : prefs.flashMode === "off" ? Camera.FlashOff : Camera.FlashAuto

            focusMode: Camera.FocusModeAuto
            whiteBalanceMode: Camera.WhiteBalanceAuto
            exposureMode: Camera.ExposureAuto

            Component.onCompleted: {
                // The droid video source replaces this camera entirely.
                if (cameraViewRoot.useDroidCamera)
                    return;

                console.log("cameraDevice: " + JSON.stringify(camera.cameraDevice));
                console.log("camera format: " + JSON.stringify(camera.cameraFormat));
                start();
            }

            onErrorChanged: {
                if(camera.error === Camera.CameraError) {
                    console.warn("Camera ERROR: " + camera.errorString);
                }
            }

            /*
              // TODO
            captureMode: prefs.captureMode
            position: prefs.position

            imageProcessing {
                colorFilter: CameraImageProcessing.ColorFilterGrayscale
                contrast: 0.66
                saturation: -0.5
            }
            */
       }
    }

    /*
     * The session lives in a Component so it can be rebuilt, which is the only
     * way to recover the preview after the camera HAL has been restarted.
     *
     * Measured on device with a harness that stops and starts camerahalserver
     * underneath a running source, exactly as the privacy switch does:
     * re-attaching a new source alone leaves the viewfinder on a single frame,
     * and detaching/re-attaching videoOutput does not help either. Qt's
     * QGstreamerMediaCaptureSession loses track of whether it has added
     * videoTee and videoOutput to its pipeline - it then logs
     * "Element 'videoTee' is not in bin" and never re-adds them, so the new
     * source pushes frames into a pipeline with no path to the sink. Building
     * a fresh session gets a fresh pipeline; measured live again in ~0.9s.
     *
     * The VideoOutput deliberately stays outside, so the zoom, rotation and
     * mirroring bindings on it survive a rebuild.
     */
    Component {
        id: captureSessionComponent

        CaptureSession {
            id: captureSession
            camera: cameraLoader.item
            imageCapture: ImageCapture {
                id: imageCapture

                onImageCaptured: (requestId, previewImage) => {
                    cameraViewRoot.imageCaptured(previewImage)
                }
                onImageSaved: (requestId, path) => {
                    FlashLed.on = false;
                    cameraViewRoot.captureDone(path);
                }
                onErrorOccurred: (requestId, error, message) => {
                    FlashLed.on = false;
                }
            }

            recorder: MediaRecorder {
                id: recorder

                outputLocation: StorageLocations.videosLocation;
            }
            videoOutput: videoOutputView
        }
    }

    Loader {
        id: captureSessionLoader
        sourceComponent: captureSessionComponent
    }


    Item {
        id: viewfinder
        anchors.fill: parent
        clip: true

        VideoOutput {
            id: videoOutputView
            anchors.fill: parent

            // PreserveAspectCrop fills the viewfinder by discarding whatever
            // does not fit, which for a 4:3 sensor in a tall viewfinder is more
            // than half the width - the preview looks heavily zoomed in before
            // any zoom is asked for. Show the whole frame and let the user zoom
            // deliberately.
            fillMode: VideoOutput.PreserveAspectFit

            transform: Scale {
                origin.x: videoOutputView.width / 2
                origin.y: videoOutputView.height / 2
                xScale: cameraViewRoot.viewfinderScale
                yScale: cameraViewRoot.viewfinderScale
            }

            orientation: cameraViewRoot.viewfinderRotation
            mirrored: cameraViewRoot.activePosition === CameraDevice.FrontFace
        }

        PinchArea {
            anchors.fill: parent
            property real pinchStartZoom: 1.0

            onPinchStarted: pinchStartZoom = cameraViewRoot.zoomFactor
            onPinchUpdated: cameraViewRoot.setZoomFactor(pinchStartZoom * pinch.scale)

            MouseArea {
                anchors.fill: parent
                // CaptureOverlay is a later sibling of CameraView in main.qml,
                // so it sits above this and keeps its own taps; nothing here
                // needs to let events through.
                onClicked: (mouse) => cameraViewRoot.focusAt(mouse.x, mouse.y)
                onDoubleClicked: { cameraViewRoot.setZoomFactor(1.0); cameraViewRoot.resetFocus(); }
                onWheel: function(wheel) {
                    cameraViewRoot.setZoomFactor(cameraViewRoot.zoomFactor
                                                 * (wheel.angleDelta.y > 0 ? 1.1 : 1 / 1.1));
                }
            }
        }
    }
    // Where the picture is, in this item's (and the window's) coordinates: the
    // VideoOutput fills the item and fits the frame in, leaving black strips.
    readonly property rect pictureRect: videoOutputView.contentRect

    // What a photo keeps of the picture when the preferences cut it to a shape: the middle, with
    // its long side photoAspect times its short one, as ImageTools cuts it. A zoom the
    // camera did not apply is cropped from the photo too, and fills pictureRect on screen, so this
    // holds with it. The whole picture in video mode, which is never cut.
    readonly property real photoAspect: prefs && prefs.captureMode === PreferencesModel.CaptureStillImage
                                        ? prefs.photoAspect : 0
    readonly property rect keptRect: keptRectOf(pictureRect, photoAspect)
    function keptRectOf(r, aspect) {
        if (aspect < 1 || r.width <= 0 || r.height <= 0)
            return r;
        var w = r.width, h = r.height;
        if (w >= h)
            w = Math.min(w, h * aspect);
        else
            h = Math.min(h, w * aspect);
        if (w >= h)
            h = Math.min(h, w / aspect);
        else
            w = Math.min(w, h / aspect);
        return Qt.rect(r.x + (r.width - w) / 2, r.y + (r.height - h) / 2, w, h);
    }

    // What the photo leaves out, dimmed.
    Item {
        objectName: "cropShade"
        anchors.fill: parent
        visible: cameraViewRoot.photoAspect >= 1 && !cameraViewRoot.clearView
        readonly property rect p: cameraViewRoot.pictureRect
        readonly property rect k: cameraViewRoot.keptRect
        readonly property color shade: Qt.rgba(0, 0, 0, 0.6)
        Rectangle { color: parent.shade; x: parent.p.x; y: parent.p.y; width: parent.p.width
                    height: parent.k.y - parent.p.y }
        Rectangle { color: parent.shade; x: parent.p.x; y: parent.k.y + parent.k.height
                    width: parent.p.width; height: parent.p.y + parent.p.height - y }
        Rectangle { color: parent.shade; x: parent.p.x; y: parent.k.y
                    width: parent.k.x - parent.p.x; height: parent.k.height }
        Rectangle { color: parent.shade; x: parent.k.x + parent.k.width; y: parent.k.y
                    width: parent.p.x + parent.p.width - x; height: parent.k.height }
    }

    GridLines {
        x: cameraViewRoot.keptRect.x
        y: cameraViewRoot.keptRect.y
        width: cameraViewRoot.keptRect.width
        height: cameraViewRoot.keptRect.height
        visible: prefs.gridEnabled && !cameraViewRoot.clearView
    }

    FocusReticle {
        x: cameraViewRoot.focusPoint.x - width / 2
        y: cameraViewRoot.focusPoint.y - height / 2
        // Hidden while recording, as on the legacy phones.
        visible: !DroidCameraFactory.recording && !cameraViewRoot.previewStarting && !cameraViewRoot.clearView
        focusStatus: cameraViewRoot.useDroidCamera ? DroidCameraFactory.focusStatus
                                                   : DroidCameraFactory.FocusIdle
    }
}
