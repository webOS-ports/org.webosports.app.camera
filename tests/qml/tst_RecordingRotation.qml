import QtQuick
import QtMultimedia
import QtTest
import LuneOS.Camera 1.0

import "../../qml"
import "../../qml/DeviceCamera.js" as DeviceCamera

/*
 * How a photo or a recording of a HAL camera is tagged: the camera's mounting
 * plus (back) or minus (front) the device's turn, and where the adaptation
 * corrects the HAL's figure for the mounting, with that correction.
 */
TestCase {
    name: "RecordingRotation"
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
        DroidCameraFactory.available = true;
    }

    function cleanup() {
        DroidCameraFactory.available = false;
        DroidCameraFactory.cameraList = [];
        DeviceCamera.backRotation = -1;
        DeviceCamera.frontRotation = -1;
    }

    /* The preferences read the adaptation's correction once, as they load,
     * so each view gets its own; they outlive the view, which reads them
     * until it is gone. */
    function view(position) {
        var prefs = prefsComponent.createObject(this);
        prefs.position = position;
        return createTemporaryObject(viewComponent, this, { prefs: prefs });
    }

    function test_follows_the_hal_mounting_data() {
        return [
            { tag: "back, upright", position: CameraDevice.BackFace, device: 0, expected: 90 },
            { tag: "back, turned", position: CameraDevice.BackFace, device: 90, expected: 180 },
            { tag: "back, upside down", position: CameraDevice.BackFace, device: 180, expected: 270 },
            { tag: "front, upright", position: CameraDevice.FrontFace, device: 0, expected: 270 },
            { tag: "front, upside down", position: CameraDevice.FrontFace, device: 180, expected: 90 }
        ];
    }
    function test_follows_the_hal_mounting(data) {
        var v = view(data.position);
        v.lastDeviceRotation = data.device;
        compare(v.recordingRotation, data.expected);
    }

    /* The Titan Pocket: the HAL says 90 for a back camera that is mounted the
     * other way up, and the adaptation corrects it by 180. Each side takes its
     * own correction. */
    function test_takes_the_adaptations_correction_data() {
        return [
            { tag: "back, upright", position: CameraDevice.BackFace, device: 0, expected: 270 },
            { tag: "back, turned", position: CameraDevice.BackFace, device: 90, expected: 0 },
            { tag: "front, upright", position: CameraDevice.FrontFace, device: 0, expected: 180 }
        ];
    }
    function test_takes_the_adaptations_correction(data) {
        DeviceCamera.backRotation = 180;
        DeviceCamera.frontRotation = 90;
        var v = view(data.position);
        v.lastDeviceRotation = data.device;
        compare(v.recordingRotation, data.expected);
    }
}
