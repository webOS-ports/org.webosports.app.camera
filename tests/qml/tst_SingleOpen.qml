import QtQuick
import QtMultimedia
import QtTest
import LuneOS.Camera 1.0

import "../../qml"

/*
 * How often the HAL camera is opened. Each open costs a HAL startup and
 * closes the preview the one before it brought up, so the app opens a camera
 * once as it starts, and again only for another camera or after the session
 * was rebuilt.
 */
TestCase {
    name: "SingleOpen"
    width: 720
    height: 1280
    when: windowShown

    Component {
        id: prefsComponent
        PreferencesModel {}
    }

    Component {
        id: viewComponent
        CameraView {
            width: 720
            height: 1280
        }
    }

    function init() {
        DroidCameraFactory.cameraList = [
            { index: 0, facing: "back", orientation: 90 },
            { index: 1, facing: "front", orientation: 270 }
        ];
        DroidCameraFactory.videoSourcesMade = [];
        DroidCameraFactory.videoSources = true;
        DroidCameraFactory.available = true;
    }

    function cleanup() {
        DroidCameraFactory.available = false;
        DroidCameraFactory.videoSources = false;
        DroidCameraFactory.videoSourcesMade = [];
        DroidCameraFactory.cameraList = [];
    }

    /* The build host's Qt has no CaptureSession.nativeVideoSource (LuneOS's
     * QtMultimedia adds it), so handing the source to the session throws
     * here - after the open, which is what is counted. */
    function quietly(call) {
        try { call(); } catch (e) { }
    }

    function view(position) {
        var prefs = prefsComponent.createObject(this);
        prefs.position = position;
        return createTemporaryObject(viewComponent, this, { prefs: prefs });
    }

    function test_one_open_as_the_app_starts_data() {
        return [
            // The front camera is not the HAL's first: the device changes as
            // the preferences arrive, which asks for it a second time.
            { tag: "front", position: CameraDevice.FrontFace, device: 1 },
            { tag: "back", position: CameraDevice.BackFace, device: 0 }
        ];
    }

    function test_one_open_as_the_app_starts(data) {
        var v = view(data.position);
        verify(v);
        wait(50);
        compare(DroidCameraFactory.videoSourcesMade, [data.device]);
        // Asking again for the camera that is open changes nothing.
        quietly(function() { v.attachDroidCamera(); });
        compare(DroidCameraFactory.videoSourcesMade, [data.device]);
    }

    function test_another_camera_is_opened() {
        var v = view(CameraDevice.BackFace);
        wait(50);
        compare(DroidCameraFactory.videoSourcesMade, [0]);
        v.prefs.position = CameraDevice.FrontFace;
        tryCompare(DroidCameraFactory, "videoSourcesMade", [0, 1]);
        v.prefs.position = CameraDevice.BackFace;
        tryCompare(DroidCameraFactory, "videoSourcesMade", [0, 1, 0]);
    }

    /* After the privacy switch the HAL is new and so is the session: the
     * same camera has to be opened again. */
    function test_the_same_camera_is_opened_again_for_a_new_session() {
        var v = view(CameraDevice.BackFace);
        wait(50);
        compare(DroidCameraFactory.videoSourcesMade, [0]);
        quietly(function() { v.__restartPreview(); });
        compare(DroidCameraFactory.videoSourcesMade, [0, 0]);
    }

    /* A camera that did not open is asked for again. */
    function test_a_failed_open_is_tried_again() {
        DroidCameraFactory.videoSources = false;
        var v = view(CameraDevice.BackFace);
        wait(50);
        compare(DroidCameraFactory.videoSourcesMade, []);
        DroidCameraFactory.videoSources = true;
        quietly(function() { v.attachDroidCamera(); });
        compare(DroidCameraFactory.videoSourcesMade, [0]);
    }
}
