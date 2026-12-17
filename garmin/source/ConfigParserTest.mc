import Toybox.Lang;
import Toybox.Test;

//! Connect IQ 單元測試（以 monkeyc --unit-test 編譯、monkeydo -t 執行）
//! 範例向量與 iOS GarminConfigCodeTests.swift 完全一致。
(:test)
function testCrc8StandardCheckVector(logger as Test.Logger) as Boolean {
    var raw = "123456789";
    var bytes = raw.toUtf8Array();
    var crc = ConfigParser.computeCrc8(bytes, bytes.size());
    var hex = ConfigParser.formatHexByte(crc);
    logger.debug("CRC-8(123456789) = " + hex);
    return crc == 0xF4 && hex.equals("F4");
}

(:test)
function testParseSpecExampleVector(logger as Test.Logger) as Boolean {
    // 與 iOS GarminConfigCodeTests 共用同一範例向量
    var code = "v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B";
    var cfg = ConfigParser.parse(code);
    if (cfg == null) {
        logger.error("Expected valid config for spec example vector");
        return false;
    }
    if (cfg.preAlertMeters != 200 || cfg.stations.size() != 5) {
        return false;
    }
    var s0 = cfg.stations[0];
    var s3 = cfg.stations[3];
    if (s0.distanceMeters != 2500 || s0.actionMask != ConfigParser.ACT_WATER) {
        return false;
    }
    var expectedMask3 = ConfigParser.ACT_GEL | ConfigParser.ACT_WATER | ConfigParser.ACT_SALT;
    if (s3.distanceMeters != 10000 || s3.actionMask != expectedMask3) {
        return false;
    }
    return ConfigParser.formatActionsShort(s3.actionMask).equals("G+W+S");
}

(:test)
function testParseNationalHighwayTemplateVector(logger as Test.Logger) as Boolean {
    // 對應 iOS FuelingPlan.nationalHighwayHalfMarathonTemplate()
    var code = "v1|p200|5000:GW|10000:GW|15000:GW|17500:WS#51";
    var cfg = ConfigParser.parse(code);
    if (cfg == null) {
        return false;
    }
    return cfg.preAlertMeters == 200
        && cfg.stations.size() == 4
        && cfg.stations[3].distanceMeters == 17500
        && cfg.stations[3].actionMask == (ConfigParser.ACT_WATER | ConfigParser.ACT_SALT);
}

(:test)
function testParseRejectsInvalidInputs(logger as Test.Logger) as Boolean {
    var badCases = [
        "",
        "v1|p200|2500:W#FF",                                        // CRC 錯誤
        "v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0b",      // 小寫 hex
        "v2|p200|5000:W#49",                                        // 版本錯誤（正確 CRC）
        "v1|p200|5000:X#DF",                                        // 未知動作碼（正確 CRC）
        "v1|p200|5000:Z#D1",                                        // 未知動作碼（正確 CRC）
        "v1|p200#13",                                               // 無水站（正確 CRC）
        "v1|p200|5000:W"                                            // 缺少 CRC
    ];
    for (var i = 0; i < badCases.size(); i++) {
        if (ConfigParser.parse(badCases[i]) != null) {
            logger.error("Should reject: " + badCases[i]);
            return false;
        }
    }

    // 超過 180 bytes 必須拒絕
    var longStr = "v1|p200";
    for (var k = 1; k <= 30; k++) {
        longStr += "|" + (k * 1000).toString() + ":GW";
    }
    longStr += "#00";
    if (longStr.toUtf8Array().size() <= ConfigParser.MAX_CODE_BYTES) {
        return false;
    }
    return ConfigParser.parse(longStr) == null;
}

(:test)
function testEngineThresholdsAndTransitions(logger as Test.Logger) as Boolean {
    var cfg = ConfigParser.parse("v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B");
    if (cfg == null) {
        return false;
    }
    var engine = new AidStationEngine(cfg);

    // p=200 -> arriving = min(50, 200*0.25) = 50
    if (engine.getArrivingMeters() != 50.0f) {
        return false;
    }

    // 2299m -> remain 201m -> pending
    var ev0 = engine.update(2299.0f);
    if (ev0 != null || engine.getActiveState() != AidStationEngine.STATE_PENDING) {
        return false;
    }

    // 2300m -> remain 200m -> preAlert（觸發一次事件）
    var ev1 = engine.update(2300.0f);
    if (ev1 == null || ev1.state != AidStationEngine.STATE_PRE_ALERT || engine.getActiveState() != AidStationEngine.STATE_PRE_ALERT) {
        return false;
    }

    // GPS 抖動退回 2290m 再前進 2310m，不重複觸發
    if (engine.update(2290.0f) != null || engine.update(2310.0f) != null) {
        return false;
    }

    // 2450m -> remain 50m -> arriving（先前已預告，不重彈 alert）
    if (engine.update(2450.0f) != null || engine.getActiveState() != AidStationEngine.STATE_ARRIVING) {
        return false;
    }

    // 2550m -> remain -50m -> 仍屬 arriving
    if (engine.update(2550.0f) != null || engine.getActiveState() != AidStationEngine.STATE_ARRIVING) {
        return false;
    }

    // 2551m -> remain -51m -> 第一站 passed，自動切到第二站 5000m (pending)
    engine.update(2551.0f);
    var nextSt = engine.getActiveStation();
    if (nextSt == null || nextSt.distanceMeters != 5000 || engine.getActiveState() != AidStationEngine.STATE_PENDING) {
        return false;
    }

    // 超過最後一站 15051m -> 全部完成
    engine.update(15051.0f);
    return engine.isAllPassed() && engine.getActiveStation() == null;
}

(:test)
function testEngineArrivingThresholdForPreAlert100(logger as Test.Logger) as Boolean {
    // 測試 p=100 時 arriving = min(50, 100 * 0.25) = 25m（與 iOS 一致）
    var payload = "v1|p100|5000:W";
    var bytes = payload.toUtf8Array();
    var crcHex = ConfigParser.formatHexByte(ConfigParser.computeCrc8(bytes, bytes.size()));
    var cfg = ConfigParser.parse(payload + "#" + crcHex);
    if (cfg == null) {
        return false;
    }
    var engine = new AidStationEngine(cfg);
    return engine.getArrivingMeters() == 25.0f
        && engine.bandFor(26.0f) == AidStationEngine.STATE_PRE_ALERT
        && engine.bandFor(25.0f) == AidStationEngine.STATE_ARRIVING
        && engine.bandFor(-50.0f) == AidStationEngine.STATE_ARRIVING
        && engine.bandFor(-50.1f) == AidStationEngine.STATE_PASSED;
}

(:test)
function testEngineCloseStationsCatchUpAlertAndReset(logger as Test.Logger) as Boolean {
    // 情境 1：兩站距 150m < p+50 (250m)，切換至第二站時處於 PRE_ALERT（remain = 99m > 0），應補發一次預告
    var cfg1 = ConfigParser.parse("v1|p200|2500:W|2650:GW#4C");
    if (cfg1 == null) {
        return false;
    }
    var eng1 = new AidStationEngine(cfg1);

    var ev0 = eng1.update(2300.0f);
    if (ev0 == null || ev0.station.distanceMeters != 2500 || ev0.state != AidStationEngine.STATE_PRE_ALERT) {
        return false;
    }

    // 2450m：第一站進站（已提醒過）、第二站進入預告（但第一站仍為活躍站）-> 不應丟失第二站提醒
    if (eng1.update(2450.0f) != null) {
        return false;
    }

    // 2551m：第一站過站，切換至第二站 2650m（remain = 99m，PRE_ALERT 且未提醒過）-> 補發一次
    var ev1 = eng1.update(2551.0f);
    if (ev1 == null || ev1.station.distanceMeters != 2650 || ev1.state != AidStationEngine.STATE_PRE_ALERT) {
        return false;
    }

    // 之後再前進或進入 ARRIVING 不得重複提醒
    if (eng1.update(2560.0f) != null || eng1.update(2600.0f) != null) {
        return false;
    }

    // reset() 應清空 _alerted，重新開始後兩站都可正常再觸發
    eng1.reset();
    var rEv0 = eng1.update(2300.0f);
    if (rEv0 == null || rEv0.station.distanceMeters != 2500 || rEv0.state != AidStationEngine.STATE_PRE_ALERT) {
        return false;
    }
    if (eng1.update(2450.0f) != null) {
        return false;
    }
    var rEv1 = eng1.update(2551.0f);
    if (rEv1 == null || rEv1.station.distanceMeters != 2650 || rEv1.state != AidStationEngine.STATE_PRE_ALERT) {
        return false;
    }

    // 情境 2：兩站距 80m，切換至第二站時已落入 ARRIVING 且 remain = 29m > 0 -> 補發一次進站提醒
    var cfg2 = ConfigParser.parse("v1|p200|2500:W|2580:GW#C3");
    if (cfg2 == null) {
        return false;
    }
    var eng2 = new AidStationEngine(cfg2);
    if (eng2.update(2300.0f) == null || eng2.update(2450.0f) != null) {
        return false;
    }
    var ev2 = eng2.update(2551.0f);
    if (ev2 == null || ev2.station.distanceMeters != 2580 || ev2.state != AidStationEngine.STATE_ARRIVING) {
        return false;
    }
    if (eng2.update(2560.0f) != null) {
        return false;
    }

    // 情境 3：兩站距 30m，切換至第二站時 remain = -21m <= 0 -> 不補發，且後續 GPS 抖動回 remain > 0 亦不補發
    var cfg3 = ConfigParser.parse("v1|p200|2500:W|2530:GW#7C");
    if (cfg3 == null) {
        return false;
    }
    var eng3 = new AidStationEngine(cfg3);
    if (eng3.update(2300.0f) == null) {
        return false;
    }
    if (eng3.update(2551.0f) != null) {
        return false;
    }
    return eng3.update(2525.0f) == null;
}
