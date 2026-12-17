import Toybox.Application;
import Toybox.Lang;
import Toybox.WatchUi;

//! Garmin Connect IQ DataField App 入口點
class AidStationApp extends Application.AppBase {
    private var _view as AidStationView?;

    public function initialize() {
        AppBase.initialize();
    }

    public function onStart(state as Dictionary?) as Void {
    }

    public function onStop(state as Dictionary?) as Void {
    }

    // 省略明確回傳型別標註以同時相容 Connect IQ SDK 4.x~6.x 與 SDK 7.x+ tuple 推斷
    public function getInitialView() {
        var view = new AidStationView();
        _view = view;
        return [ view ];
    }

    //! 使用者於 Garmin Connect App 更新設定碼後即時重載
    public function onSettingsChanged() as Void {
        var view = _view;
        if (view != null) {
            view.reloadConfig();
        }
        WatchUi.requestUpdate();
    }
}
