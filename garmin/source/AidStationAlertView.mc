import Toybox.Graphics;
import Toybox.Lang;
import Toybox.WatchUi;

//! DataField.showAlert 彈窗視圖（需 Connect IQ API >= 3.2.0）
//!
//! 實機於 FR955 的彈窗停留時間、提示音／震動行為與在多欄位頁面上的覆蓋效果，
//! 需依 garmin/README.md 實機 spike 清單驗證。
class AidStationAlertView extends WatchUi.DataFieldAlert {
    private var _headerText as String;
    private var _distanceText as String;
    private var _actionText as String;
    private var _isArriving as Boolean;

    public function initialize(headerText as String, distanceText as String, actionText as String, isArriving as Boolean) {
        DataFieldAlert.initialize();
        _headerText = headerText;
        _distanceText = distanceText;
        _actionText = actionText;
        _isArriving = isArriving;
    }

    public function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var bg = _isArriving ? Graphics.COLOR_YELLOW : Graphics.COLOR_WHITE;
        var fg = Graphics.COLOR_BLACK;
        var accent = _isArriving ? Graphics.COLOR_RED : Graphics.COLOR_BLUE;

        dc.setColor(fg, bg);
        dc.clear();

        // 外圈提示框
        dc.setColor(accent, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawRectangle(4, 4, w - 8, h - 8);
        dc.setPenWidth(1);

        var cx = w / 2;

        // 上方站點標題
        dc.setColor(accent, Graphics.COLOR_TRANSPARENT);
        dc.drawText(
            cx,
            (h * 22) / 100,
            Graphics.FONT_SMALL,
            _headerText,
            Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER
        );

        // 中央剩餘距離
        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(
            cx,
            h / 2,
            Graphics.FONT_LARGE,
            _distanceText,
            Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER
        );

        // 下方補給動作
        var actionFont = Graphics.FONT_MEDIUM;
        if (dc.getTextWidthInPixels(_actionText, actionFont) > w - 24) {
            actionFont = Graphics.FONT_SMALL;
        }
        dc.drawText(
            cx,
            (h * 78) / 100,
            actionFont,
            _actionText,
            Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER
        );
    }
}
