import Toybox.Lang;

//! 單一水站解析結果（純資料，低記憶體）
class ParsedStation {
    public var distanceMeters as Number;
    public var actionMask as Number;

    public function initialize(distance as Number, mask as Number) {
        distanceMeters = distance;
        actionMask = mask;
    }
}

//! 完整補給設定解析結果
class ParsedConfig {
    public var preAlertMeters as Number;
    public var stations as Array<ParsedStation>;

    public function initialize(preAlert as Number, stationList as Array<ParsedStation>) {
        preAlertMeters = preAlert;
        stations = stationList;
    }
}

//! 設定碼解析與 CRC-8 驗證（與 iOS GarminConfigCode.swift 一致）
//!
//! 格式：v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B
//! - 總長 <= 180 bytes
//! - 動作碼：G=能量膠、W=補水、S=鹽錠、B=能量棒（對應 iOS FuelingAction）
//! - 尾碼 CRC-8：多項式 0x07，初始值 0x00，對 '#' 之前全部位元組計算，2 位大寫 hex
module ConfigParser {
    const MAX_CODE_BYTES = 180;
    const MIN_PRE_ALERT  = 10;
    const MAX_PRE_ALERT  = 5000;
    const MAX_STATION_M  = 500000; // 500 km 防溢位上限

    const ACT_GEL   = 1;
    const ACT_WATER = 2;
    const ACT_SALT  = 4;
    const ACT_BAR   = 8;

    const HEX_DIGITS = "0123456789ABCDEF";

    //! 計算 CRC-8（poly = 0x07, init = 0x00, MSB-first, no reflect, xorout = 0x00）
    function computeCrc8(bytes as Array<Number>, length as Number) as Number {
        var crc = 0;
        for (var i = 0; i < length; i++) {
            crc = crc ^ (bytes[i] & 0xFF);
            for (var bit = 0; bit < 8; bit++) {
                if ((crc & 0x80) != 0) {
                    crc = ((crc << 1) ^ 0x07) & 0xFF;
                } else {
                    crc = (crc << 1) & 0xFF;
                }
            }
        }
        return crc;
    }

    //! 將 0..255 轉為 2 位大寫十六進位字串
    function formatHexByte(value as Number) as String {
        var v = value & 0xFF;
        var hi = (v >> 4) & 0x0F;
        var lo = v & 0x0F;
        var s1 = HEX_DIGITS.substring(hi, hi + 1);
        var s2 = HEX_DIGITS.substring(lo, lo + 1);
        if (s1 == null || s2 == null) {
            return "00";
        }
        return s1 + s2;
    }

    //! 去除前後空白/換行（僅供從 Garmin Connect Settings 讀取字串時做容錯；仍先檢查總長度）
    function trimOuterWhitespace(raw as String?) as String? {
        if (raw == null) {
            return null;
        }
        var bytes = raw.toUtf8Array();
        var n = bytes.size();
        if (n == 0 || n > MAX_CODE_BYTES) {
            return null;
        }
        var start = 0;
        while (start < n && _isWhitespace(bytes[start])) {
            start++;
        }
        var end = n;
        while (end > start && _isWhitespace(bytes[end - 1])) {
            end--;
        }
        if (start >= end) {
            return "";
        }
        if (start == 0 && end == n) {
            return raw;
        }
        // 只保留 ASCII 範圍切片；若含非 ASCII 則直接交給 parse() 拒絕
        for (var i = start; i < end; i++) {
            if (bytes[i] < 0x20 || bytes[i] > 0x7E) {
                return raw;
            }
        }
        return raw.substring(start, end);
    }

    //! 嚴格解析設定碼；任何格式或 CRC 錯誤皆回傳 null（不拋出例外）
    function parse(raw as String?) as ParsedConfig? {
        if (raw == null) {
            return null;
        }
        try {
            var bytes = raw.toUtf8Array();
            var totalLen = bytes.size();
            if (totalLen < 12 || totalLen > MAX_CODE_BYTES) {
                return null;
            }

            // 全部位元組必須為可見 ASCII（0x20..0x7E），並精準定位 '#'
            var hashIdx = -1;
            for (var i = 0; i < totalLen; i++) {
                var b = bytes[i];
                if (b < 0x20 || b > 0x7E) {
                    return null;
                }
                if (b == 35) { // '#'
                    if (hashIdx != -1) {
                        return null; // 不允許出現多個 '#'
                    }
                    hashIdx = i;
                }
            }

            // '#' 後方必須恰好為 2 位大寫 hex
            if (hashIdx <= 0 || hashIdx != totalLen - 3) {
                return null;
            }
            var hi = _parseUpperHexNibble(bytes[hashIdx + 1]);
            var lo = _parseUpperHexNibble(bytes[hashIdx + 2]);
            if (hi < 0 || lo < 0) {
                return null;
            }
            var expectedCrc = (hi << 4) | lo;
            var actualCrc = computeCrc8(bytes, hashIdx);
            if (actualCrc != expectedCrc) {
                return null;
            }

            // 逐段解析 '#' 之前的 payload（以 '|' 分隔）
            var segIndex = 0;
            var segStart = 0;
            var preAlert = -1;
            var stations = [] as Array<ParsedStation>;

            for (var pos = 0; pos <= hashIdx; pos++) {
                if (pos == hashIdx || bytes[pos] == 124) { // '|'
                    var segLen = pos - segStart;
                    if (segLen <= 0) {
                        return null;
                    }
                    if (segIndex == 0) {
                        // 必須為 "v1"
                        if (segLen != 2 || bytes[segStart] != 118 || bytes[segStart + 1] != 49) {
                            return null;
                        }
                    } else if (segIndex == 1) {
                        // 必須為 "p<int>"
                        if (segLen < 2 || bytes[segStart] != 112) { // 'p'
                            return null;
                        }
                        preAlert = _parsePositiveInt(bytes, segStart + 1, pos, MAX_PRE_ALERT);
                        if (preAlert < MIN_PRE_ALERT || preAlert > MAX_PRE_ALERT) {
                            return null;
                        }
                    } else {
                        var st = _parseStation(bytes, segStart, pos);
                        if (st == null) {
                            return null;
                        }
                        stations.add(st);
                    }
                    segIndex++;
                    segStart = pos + 1;
                }
            }

            if (preAlert < MIN_PRE_ALERT || stations.size() == 0) {
                return null;
            }

            _sortStationsByDistance(stations);
            return new ParsedConfig(preAlert, stations);
        } catch (ex) {
            return null;
        }
    }

    //! 完整動作名稱（適合寬/大欄位），例如 "GEL+H2O+SALT"
    function formatActionsFull(mask as Number) as String {
        var out = "";
        if ((mask & ACT_GEL) != 0) {
            out = _appendToken(out, "GEL", "+");
        }
        if ((mask & ACT_WATER) != 0) {
            out = _appendToken(out, "H2O", "+");
        }
        if ((mask & ACT_SALT) != 0) {
            out = _appendToken(out, "SALT", "+");
        }
        if ((mask & ACT_BAR) != 0) {
            out = _appendToken(out, "BAR", "+");
        }
        return out;
    }

    //! 中等精簡動作碼（適合中欄位），例如 "G+W+S"
    function formatActionsShort(mask as Number) as String {
        var out = "";
        if ((mask & ACT_GEL) != 0) {
            out = _appendToken(out, "G", "+");
        }
        if ((mask & ACT_WATER) != 0) {
            out = _appendToken(out, "W", "+");
        }
        if ((mask & ACT_SALT) != 0) {
            out = _appendToken(out, "S", "+");
        }
        if ((mask & ACT_BAR) != 0) {
            out = _appendToken(out, "B", "+");
        }
        return out;
    }

    //! 極簡動作碼（適合極窄/單行小欄位），例如 "GWS"
    function formatActionsCompact(mask as Number) as String {
        var out = "";
        if ((mask & ACT_GEL) != 0) {
            out += "G";
        }
        if ((mask & ACT_WATER) != 0) {
            out += "W";
        }
        if ((mask & ACT_SALT) != 0) {
            out += "S";
        }
        if ((mask & ACT_BAR) != 0) {
            out += "B";
        }
        return out;
    }

    //! 水站里程短標籤（例：5000 -> "5K"、17500 -> "17.5K"、2500 -> "2.5K"、800 -> "800m"）
    function formatStationTag(distanceMeters as Number) as String {
        if (distanceMeters < 1000) {
            return distanceMeters.toString() + "m";
        }
        var wholeKm = distanceMeters / 1000;
        var remMeters = distanceMeters % 1000;
        if (remMeters == 0) {
            return wholeKm.toString() + "K";
        }
        if (remMeters % 100 == 0) {
            return wholeKm.toString() + "." + (remMeters / 100).toString() + "K";
        }
        var kmFloat = distanceMeters.toFloat() / 1000.0f;
        return kmFloat.format("%.2f") + "K";
    }

    // MARK: - Private helpers

    function _isWhitespace(b as Number) as Boolean {
        return b == 32 || b == 9 || b == 10 || b == 13;
    }

    function _parseUpperHexNibble(b as Number) as Number {
        if (b >= 48 && b <= 57) { // '0'..'9'
            return b - 48;
        }
        if (b >= 65 && b <= 70) { // 'A'..'F'
            return b - 65 + 10;
        }
        return -1;
    }

    function _parsePositiveInt(bytes as Array<Number>, start as Number, end as Number, maxVal as Number) as Number {
        if (start >= end) {
            return -1;
        }
        var val = 0;
        for (var i = start; i < end; i++) {
            var b = bytes[i];
            if (b < 48 || b > 57) {
                return -1;
            }
            val = val * 10 + (b - 48);
            if (val > maxVal) {
                return -1;
            }
        }
        return val > 0 ? val : -1;
    }

    function _parseStation(bytes as Array<Number>, start as Number, end as Number) as ParsedStation? {
        var colonIdx = -1;
        for (var i = start; i < end; i++) {
            if (bytes[i] == 58) { // ':'
                if (colonIdx != -1) {
                    return null;
                }
                colonIdx = i;
            }
        }
        if (colonIdx <= start || colonIdx >= end - 1) {
            return null;
        }

        var dist = _parsePositiveInt(bytes, start, colonIdx, MAX_STATION_M);
        if (dist <= 0) {
            return null;
        }

        var mask = 0;
        for (var j = colonIdx + 1; j < end; j++) {
            var ch = bytes[j];
            if (ch == 71) {        // 'G'
                mask = mask | ACT_GEL;
            } else if (ch == 87) { // 'W'
                mask = mask | ACT_WATER;
            } else if (ch == 83) { // 'S'
                mask = mask | ACT_SALT;
            } else if (ch == 66) { // 'B'
                mask = mask | ACT_BAR;
            } else {
                return null;
            }
        }
        if (mask == 0) {
            return null;
        }
        return new ParsedStation(dist, mask);
    }

    function _sortStationsByDistance(stations as Array<ParsedStation>) as Void {
        var n = stations.size();
        for (var i = 1; i < n; i++) {
            var key = stations[i];
            var j = i - 1;
            while (j >= 0 && stations[j].distanceMeters > key.distanceMeters) {
                stations[j + 1] = stations[j];
                j--;
            }
            stations[j + 1] = key;
        }
    }

    function _appendToken(base as String, token as String, sep as String) as String {
        if (base.length() == 0) {
            return token;
        }
        return base + sep + token;
    }
}
