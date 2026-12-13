import QtQuick
import QtTest
import LuneOS.Camera 1.0

import "../../qml"

/*
 * A photo cut to a shape in the preferences: the viewfinder shades what it
 * leaves out, the middle of the picture with its long side so many times its
 * short one, as ImageTools cuts it, and only in photo mode.
 */
TestCase {
    name: "PhotoShape"
    width: 720
    height: 1280
    when: windowShown

    PreferencesModel { id: preferences }

    Component {
        id: viewComponent
        CameraView {
            width: 720
            height: 1280
            prefs: preferences
        }
    }

    function cleanup() {
        preferences.aspectRatio = "";
        preferences.captureMode = PreferencesModel.CaptureStillImage;
    }

    function test_aspect_from_the_choice() {
        compare(preferences.photoAspect, 0);
        preferences.aspectRatio = "4:3";
        compare(preferences.photoAspect, 4 / 3);
        preferences.aspectRatio = "1:1";
        compare(preferences.photoAspect, 1);
        preferences.aspectRatio = "something else";
        compare(preferences.photoAspect, 0);
    }

    function test_kept_rect_data() {
        return [
            { tag: "4:3 landscape, square", r: Qt.rect(0, 160, 720, 540), aspect: 1, kept: Qt.rect(90, 160, 540, 540) },
            { tag: "4:3 portrait, square", r: Qt.rect(0, 160, 720, 960), aspect: 1, kept: Qt.rect(0, 280, 720, 720) },
            { tag: "4:3 kept 4:3", r: Qt.rect(0, 160, 720, 960), aspect: 4 / 3, kept: Qt.rect(0, 160, 720, 960) },
            { tag: "16:9 portrait, 4:3", r: Qt.rect(0, 0, 720, 1280), aspect: 4 / 3, kept: Qt.rect(0, 160, 720, 960) },
            { tag: "16:9 landscape, 4:3", r: Qt.rect(0, 0, 1280, 720), aspect: 4 / 3, kept: Qt.rect(160, 0, 960, 720) },
            { tag: "square, 4:3", r: Qt.rect(0, 0, 720, 720), aspect: 4 / 3, kept: Qt.rect(0, 90, 720, 540) },
            { tag: "whole frame", r: Qt.rect(0, 160, 720, 960), aspect: 0, kept: Qt.rect(0, 160, 720, 960) }
        ];
    }
    function test_kept_rect(data) {
        var view = createTemporaryObject(viewComponent, this);
        compare(view.keptRectOf(data.r, data.aspect), data.kept);
    }

    /* What the shade (and the grid) follow. That the shade is shown is checked
     * in tests/screens, in the whole app: here the view is not in a window. */
    function test_cut_in_photo_mode_only() {
        var view = createTemporaryObject(viewComponent, this);
        compare(view.photoAspect, 0, "nothing cut with the whole frame");
        preferences.aspectRatio = "1:1";
        compare(view.photoAspect, 1, "cut to a square");
        preferences.captureMode = PreferencesModel.CaptureVideo;
        compare(view.photoAspect, 0, "a recording is kept whole");
    }
}
