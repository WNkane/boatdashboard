import Toybox.Activity;
import Toybox.Application;
import Toybox.Application.Properties;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.WatchUi;

//! Forerunner 955 跑步水站補給 DataField 主視圖
//!
//! - compute(info)：使用 info.elapsedDistance 驅動 AidStationEngine，跨站切換並嘗試 showAlert
//! - onUpdate(dc)：大字剩餘距離（m/km）、下一站動作、預告/進站高對比反白、自適應欄位尺寸
class AidStationView extends WatchUi.DataField {
    private var _engine as AidStationEngine?;
    private var _configError as Boolean = true;
    private var _enableAlert as Boolean = true;
    private var _alertDegraded as Boolean = false;

    public function initialize() {
        DataField.initialize();
        reloadConfig();
    }

    //! 重新讀取 Properties 設定碼與提醒開關（啟動與 onSettingsChanged 時呼叫）
    public function reloadConfig() as Void {
        var rawCode = null as String?;
        var enableFlag = true;

        try {
            var codeVal = Properties.getValue("planCode");
            if (codeVal instanceof String) {
                rawCode = codeVal as String;
            }
        } catch (ex) {
            rawCode = null;
        }

        try {
            var alertVal = Properties.getValue("enableAlert");
            if (alertVal instanceof Boolean) {
                enableFlag = alertVal as Boolean;
            }
        } catch (ex) {
            enableFlag = true;
        }

        _enableAlert = enableFlag;
        _alertDegraded = false;

        var trimmed = ConfigParser.trimOuterWhitespace(rawCode);
        var parsed = ConfigParser.parse(trimmed);
        if (parsed == null) {
            _engine = null;
            _configError = true;
        } else {
            _engine = new AidStationEngine(parsed);
            _configError = false;
        }
    }

    public function onTimerReset() as Void {
        var engine = _engine;
        if (engine != null) {
            engine.reset();
        }
    }

    public function compute(info as Activity.Info) as Void {
        var engine = _engine;
        if (_configError || engine == null) {
            return;
        }

        // 僅於活動計時進行中才推進狀態機並觸發提醒，避免未開始或暫停時吃掉預告或誤彈窗
        var timerState = info.timerState;
        if (timerState == null || timerState != Activity.TIMER_STATE_ON) {
            return;
        }

        var dist = 0.0f;
        var elapsed = info.elapsedDistance;
        if (elapsed != null) {
            dist = elapsed;
        }

        var alertEvent = engine.update(dist);
        if (alertEvent != null) {
            _tryShowAlert(alertEvent);
        }
    }

    public function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var bgTheme = getBackgroundColor();
        var darkTheme = (bgTheme == Graphics.COLOR_BLACK);

        var engine = _engine;
        if (_configError || engine == null) {
            _drawError(dc, w, h, darkTheme);
            return;
        }

        if (engine.isAllPassed()) {
            _drawDone(dc, w, h, darkTheme);
            return;
        }

        var station = engine.getActiveStation();
        if (station == null) {
            _drawDone(dc, w, h, darkTheme);
            return;
        }

        var state = engine.getActiveState();
        var remain = engine.getActiveRemainMeters();
        var isPreAlert = (state == AidStationEngine.STATE_PRE_ALERT);
        var isArriving = (state == AidStationEngine.STATE_ARRIVING);
        var isAlertBand = (isPreAlert || isArriving);

        // 決定配色：一般狀態跟隨系統黑/白底；預告高對比反白；進站改黃底黑字（MIP 日光高對比）
        var bg = darkTheme ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE;
        var fg = darkTheme ? Graphics.COLOR_WHITE : Graphics.COLOR_BLACK;
        var subFg = darkTheme ? Graphics.COLOR_LT_GRAY : Graphics.COLOR_DK_GRAY;
        var borderColor = Graphics.COLOR_TRANSPARENT;

        if (isArriving) {
            bg = Graphics.COLOR_YELLOW;
            fg = Graphics.COLOR_BLACK;
            subFg = Graphics.COLOR_BLACK;
            borderColor = Graphics.COLOR_RED;
        } else if (isPreAlert) {
            // 高對比反白（黑底 -> 白底黑字；白底 -> 黑底白字）
            bg = darkTheme ? Graphics.COLOR_WHITE : Graphics.COLOR_BLACK;
            fg = darkTheme ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE;
            subFg = fg;
            borderColor = darkTheme ? Graphics.COLOR_ORANGE : Graphics.COLOR_YELLOW;
        }

        dc.setColor(fg, bg);
        dc.clear();

        if (isAlertBand) {
            dc.setColor(borderColor, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(3);
            dc.drawRectangle(1, 1, w - 2, h - 2);
            dc.setPenWidth(1);
        }

        // 計算安全繪製區域（考量圓形錶面上下弧邊遮擋）
        var obscure = getObscurityFlags();
        var padX = 6;
        if ((obscure & WatchUi.OBSCURE_LEFT) != 0 || (obscure & WatchUi.OBSCURE_RIGHT) != 0) {
            padX = 12;
        }
        if ((obscure & WatchUi.OBSCURE_TOP) != 0 || (obscure & WatchUi.OBSCURE_BOTTOM) != 0) {
            if (padX < 14 && w >= 140) {
                padX = 14;
            }
        }
        var availW = w - padX * 2;
        if (availW < 40) {
            availW = w - 4;
        }

        // 格式化距離數字與單位
        var distParts = _formatDistanceParts(remain);
        var numStr = distParts[0];
        var unitStr = distParts[1];
        var stationTag = ConfigParser.formatStationTag(station.distanceMeters);

        // 依欄位高度自適應排版：高/全螢幕、中等、精簡小欄
        if (h >= 120) {
            _drawTallLayout(dc, w, h, availW, fg, subFg, stationTag, numStr, unitStr, station.actionMask, isPreAlert, isArriving);
        } else if (h >= 65) {
            _drawMediumLayout(dc, w, h, availW, fg, subFg, stationTag, numStr, unitStr, station.actionMask, isArriving);
        } else {
            _drawCompactLayout(dc, w, h, availW, fg, subFg, numStr, unitStr, station.actionMask);
        }
    }

    // MARK: - Alert (Safe Degradation)

    private function _tryShowAlert(event as AidStationAlertEvent) as Void {
        if (!_enableAlert || _alertDegraded) {
            return;
        }
        if ((WatchUi has :DataFieldAlert) && (self has :showAlert)) {
            try {
                var isArriving = (event.state == AidStationEngine.STATE_ARRIVING);
                var tag = ConfigParser.formatStationTag(event.station.distanceMeters);
                var header = isArriving ? ("NOW " + tag) : ("AID " + tag);
                var distParts = _formatDistanceParts(event.remainMeters);
                var distText = distParts[0] + distParts[1];
                var actionText = ConfigParser.formatActionsFull(event.station.actionMask);
                var alertView = new AidStationAlertView(header, distText, actionText, isArriving);
                self.showAlert(alertView);
            } catch (ex) {
                // 單次呼叫失敗（如系統忙碌或其他彈窗佔用）僅略過本次，不永久關閉後續站點彈窗；
                // 當次仍由欄位高對比反白持續提醒
            }
        } else {
            // 僅裝置/韌體不支援 DataFieldAlert / showAlert 時永久降級
            _alertDegraded = true;
        }
    }

    // MARK: - Layouts

    private function _drawTallLayout(
        dc as Graphics.Dc,
        w as Number,
        h as Number,
        availW as Number,
        fg as Number,
        subFg as Number,
        stationTag as String,
        numStr as String,
        unitStr as String,
        actionMask as Number,
        isPreAlert as Boolean,
        isArriving as Boolean
    ) as Void {
        var cx = w / 2;
        var prefix = isArriving ? "NOW " : (isPreAlert ? "PRE " : "AID ");
        var header = prefix + stationTag;

        // 上方：站點標籤
        var headerFont = _pickTextFont(dc, header, [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, (h * 20) / 100);
        dc.setColor(subFg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (h * 22) / 100, headerFont, header, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // 中央：大字剩餘距離（數字使用 NUMBER 字型 + 單位使用一般字型，確保 FR955 顯示 m/km 不缺字）
        _drawBigDistance(dc, cx, (h * 50) / 100, availW, (h * 38) / 100, fg, numStr, unitStr);

        // 下方：補給動作（優先顯示完整詞，放不下自動降級為短碼）
        var actionText = _pickBestActionText(dc, actionMask, availW, Graphics.FONT_MEDIUM);
        var actionFont = _pickTextFont(dc, actionText, [Graphics.FONT_MEDIUM, Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, (h * 24) / 100);
        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (h * 78) / 100, actionFont, actionText, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    private function _drawMediumLayout(
        dc as Graphics.Dc,
        w as Number,
        h as Number,
        availW as Number,
        fg as Number,
        subFg as Number,
        stationTag as String,
        numStr as String,
        unitStr as String,
        actionMask as Number,
        isArriving as Boolean
    ) as Void {
        var cx = w / 2;

        // 上半部：大字剩餘距離
        _drawBigDistance(dc, cx, (h * 36) / 100, availW, (h * 52) / 100, fg, numStr, unitStr);

        // 下半部：動作（寬欄位一併顯示站點里程，例 "5K GEL+H2O"；窄欄位顯示 "GEL+H2O" 或 "G+W"）
        var actionFull = ConfigParser.formatActionsFull(actionMask);
        var actionShort = ConfigParser.formatActionsShort(actionMask);
        var actionCompact = ConfigParser.formatActionsCompact(actionMask);
        var candidate = isArriving ? ("NOW " + actionFull) : (stationTag + " " + actionFull);

        var bottomText = candidate;
        var bottomFont = Graphics.FONT_SMALL;
        if (dc.getTextWidthInPixels(candidate, Graphics.FONT_SMALL) <= availW) {
            bottomText = candidate;
            bottomFont = Graphics.FONT_SMALL;
        } else if (dc.getTextWidthInPixels(actionFull, Graphics.FONT_SMALL) <= availW) {
            bottomText = actionFull;
            bottomFont = Graphics.FONT_SMALL;
        } else if (dc.getTextWidthInPixels(actionFull, Graphics.FONT_TINY) <= availW) {
            bottomText = actionFull;
            bottomFont = Graphics.FONT_TINY;
        } else if (dc.getTextWidthInPixels(actionShort, Graphics.FONT_SMALL) <= availW) {
            bottomText = actionShort;
            bottomFont = Graphics.FONT_SMALL;
        } else {
            bottomText = actionCompact;
            bottomFont = _pickTextFont(dc, bottomText, [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, (h * 38) / 100);
        }

        dc.setColor(subFg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (h * 76) / 100, bottomFont, bottomText, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    private function _drawCompactLayout(
        dc as Graphics.Dc,
        w as Number,
        h as Number,
        availW as Number,
        fg as Number,
        subFg as Number,
        numStr as String,
        unitStr as String,
        actionMask as Number
    ) as Void {
        var cx = w / 2;
        var distText = numStr + unitStr;

        if (w >= 160) {
            // 寬但矮的單列欄位：水平排列 "200m G+W"
            var act = ConfigParser.formatActionsShort(actionMask);
            var combined = distText + " " + act;
            if (dc.getTextWidthInPixels(combined, Graphics.FONT_MEDIUM) > availW) {
                combined = distText + " " + ConfigParser.formatActionsCompact(actionMask);
            }
            var font = _pickTextFont(dc, combined, [Graphics.FONT_MEDIUM, Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, h - 6);
            dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, h / 2, font, combined, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        } else {
            // 極窄小欄位：上下兩行精簡呈現
            var topFont = _pickTextFont(dc, distText, [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, (h * 50) / 100);
            var act = ConfigParser.formatActionsCompact(actionMask);
            var botFont = _pickTextFont(dc, act, [Graphics.FONT_TINY, Graphics.FONT_XTINY], availW, (h * 42) / 100);
            dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, (h * 30) / 100, topFont, distText, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            dc.setColor(subFg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, (h * 74) / 100, botFont, act, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        }
    }

    private function _drawError(dc as Graphics.Dc, w as Number, h as Number, darkTheme as Boolean) as Void {
        var bg = darkTheme ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE;
        var fg = Graphics.COLOR_RED;
        dc.setColor(fg, bg);
        dc.clear();

        var msg = "CFG ERR";
        var font = _pickTextFont(dc, msg, [Graphics.FONT_MEDIUM, Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], w - 12, h - 8);
        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, h / 2, font, msg, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    private function _drawDone(dc as Graphics.Dc, w as Number, h as Number, darkTheme as Boolean) as Void {
        var bg = darkTheme ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE;
        var fg = darkTheme ? Graphics.COLOR_GREEN : Graphics.COLOR_DK_GREEN;
        var subFg = darkTheme ? Graphics.COLOR_LT_GRAY : Graphics.COLOR_DK_GRAY;
        dc.setColor(fg, bg);
        dc.clear();

        if (h >= 90) {
            var titleFont = _pickTextFont(dc, "AID", [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], w - 12, (h * 25) / 100);
            var doneFont = _pickTextFont(dc, "DONE", [Graphics.FONT_LARGE, Graphics.FONT_MEDIUM, Graphics.FONT_SMALL], w - 12, (h * 45) / 100);
            dc.setColor(subFg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(w / 2, (h * 30) / 100, titleFont, "AID", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(w / 2, (h * 62) / 100, doneFont, "DONE", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        } else {
            var label = (w >= 150) ? "AID DONE" : "DONE";
            var font = _pickTextFont(dc, label, [Graphics.FONT_MEDIUM, Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY], w - 12, h - 8);
            dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
            dc.drawText(w / 2, h / 2, font, label, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        }
    }

    // MARK: - Typography Helpers

    //! 繪製「大字數字 + 緊鄰單位」，避免在 FONT_NUMBER_* 中渲染英文字母缺字
    private function _drawBigDistance(
        dc as Graphics.Dc,
        cx as Number,
        cy as Number,
        maxW as Number,
        maxH as Number,
        fg as Number,
        numStr as String,
        unitStr as String
    ) as Void {
        var numFonts = [
            Graphics.FONT_NUMBER_HOT,
            Graphics.FONT_NUMBER_MEDIUM,
            Graphics.FONT_NUMBER_MILD,
            Graphics.FONT_LARGE,
            Graphics.FONT_MEDIUM,
            Graphics.FONT_SMALL
        ];
        var unitFonts = [
            Graphics.FONT_SMALL,
            Graphics.FONT_TINY,
            Graphics.FONT_XTINY,
            Graphics.FONT_TINY,
            Graphics.FONT_XTINY,
            Graphics.FONT_XTINY
        ];

        var chosenNumFont = Graphics.FONT_SMALL;
        var chosenUnitFont = Graphics.FONT_XTINY;
        var chosenNumW = 0;
        var chosenUnitW = 0;
        var gap = 2;

        for (var i = 0; i < numFonts.size(); i++) {
            var nf = numFonts[i];
            var uf = unitFonts[i];
            var nDim = dc.getTextDimensions(numStr, nf);
            var uDim = dc.getTextDimensions(unitStr, uf);
            var totalW = nDim[0] + gap + uDim[0];
            if (totalW <= maxW && nDim[1] <= maxH) {
                chosenNumFont = nf;
                chosenUnitFont = uf;
                chosenNumW = nDim[0];
                chosenUnitW = uDim[0];
                break;
            }
            if (i == numFonts.size() - 1) {
                chosenNumFont = nf;
                chosenUnitFont = uf;
                chosenNumW = nDim[0];
                chosenUnitW = uDim[0];
            }
        }

        var totalWidth = chosenNumW + gap + chosenUnitW;
        var startX = cx - (totalWidth / 2);

        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        dc.drawText(
            startX,
            cy,
            chosenNumFont,
            numStr,
            Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER
        );
        dc.drawText(
            startX + chosenNumW + gap,
            cy + 2,
            chosenUnitFont,
            unitStr,
            Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER
        );
    }

    private function _pickBestActionText(
        dc as Graphics.Dc,
        mask as Number,
        maxW as Number,
        preferredFont as Graphics.FontDefinition
    ) as String {
        var full = ConfigParser.formatActionsFull(mask);
        if (dc.getTextWidthInPixels(full, preferredFont) <= maxW) {
            return full;
        }
        if (dc.getTextWidthInPixels(full, Graphics.FONT_SMALL) <= maxW) {
            return full;
        }
        var shortTxt = ConfigParser.formatActionsShort(mask);
        if (dc.getTextWidthInPixels(shortTxt, Graphics.FONT_SMALL) <= maxW) {
            return shortTxt;
        }
        return ConfigParser.formatActionsCompact(mask);
    }

    private function _pickTextFont(
        dc as Graphics.Dc,
        text as String,
        fonts as Array<Graphics.FontDefinition>,
        maxW as Number,
        maxH as Number
    ) as Graphics.FontDefinition {
        for (var i = 0; i < fonts.size(); i++) {
            var dim = dc.getTextDimensions(text, fonts[i]);
            if (dim[0] <= maxW && dim[1] <= maxH) {
                return fonts[i];
            }
        }
        return fonts[fonts.size() - 1];
    }

    //! 回傳 [數值字串, 單位字串]，例如 ["200", "m"]、["2.50", "km"]、["12.5", "km"]、["0", "m"]
    private function _formatDistanceParts(remainMeters as Float) as Array<String> {
        if (remainMeters <= 0.0f) {
            return ["0", "m"];
        }
        if (remainMeters < 1000.0f) {
            var roundedM = Math.round(remainMeters).toNumber();
            if (roundedM >= 1000) {
                return ["1.00", "km"];
            }
            return [roundedM.toString(), "m"];
        }
        var km = remainMeters / 1000.0f;
        if (km < 10.0f) {
            return [km.format("%.2f"), "km"];
        }
        return [km.format("%.1f"), "km"];
    }
}
