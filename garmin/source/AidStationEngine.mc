import Toybox.Lang;

//! 進入預告/進站時回傳給 DataField 的一次性觸發資訊
class AidStationAlertEvent {
    public var station as ParsedStation;
    public var state as Number;
    public var remainMeters as Float;

    public function initialize(st as ParsedStation, stState as Number, remain as Float) {
        station = st;
        state = stState;
        remainMeters = remain;
    }
}

//! 水站預告狀態機（與 iOS AidStationAlertEngine.swift 門檻與單調邏輯一致）
//!
//! 數線分割（remain = station.distanceMeters - elapsedDistance）：
//! - remain > preAlertTrigger                 -> STATE_PENDING
//! - arrivingMeters < remain <= preAlert      -> STATE_PRE_ALERT
//! - PASSED_METERS <= remain <= arriving      -> STATE_ARRIVING
//! - remain < PASSED_METERS (-50m)            -> STATE_PASSED
class AidStationEngine {
    public const STATE_PENDING   = 0;
    public const STATE_PRE_ALERT = 1;
    public const STATE_ARRIVING  = 2;
    public const STATE_PASSED    = 3;

    public const PASSED_METERS = -50.0f;

    private var _stations as Array<ParsedStation>;
    private var _stationStates as Array<Number>;
    private var _alerted as Array<Boolean>;
    private var _preAlertTrigger as Float;
    private var _arrivingMeters as Float;

    private var _activeIndex as Number;
    private var _activeRemain as Float;
    private var _allPassed as Boolean;

    public function initialize(config as ParsedConfig) {
        _stations = config.stations;
        _preAlertTrigger = config.preAlertMeters.toFloat();
        var quarter = _preAlertTrigger * 0.25f;
        _arrivingMeters = (quarter < 50.0f) ? quarter : 50.0f;

        var count = _stations.size();
        _stationStates = new Array<Number>[count];
        _alerted = new Array<Boolean>[count];
        for (var i = 0; i < count; i++) {
            _stationStates[i] = STATE_PENDING;
            _alerted[i] = false;
        }

        _activeIndex = (count > 0) ? 0 : -1;
        _activeRemain = (count > 0) ? _stations[0].distanceMeters.toFloat() : 0.0f;
        _allPassed = (count == 0);
    }

    public function getPreAlertTrigger() as Float {
        return _preAlertTrigger;
    }

    public function getArrivingMeters() as Float {
        return _arrivingMeters;
    }

    public function isAllPassed() as Boolean {
        return _allPassed;
    }

    public function getActiveStation() as ParsedStation? {
        if (_allPassed || _activeIndex < 0 || _activeIndex >= _stations.size()) {
            return null;
        }
        return _stations[_activeIndex];
    }

    public function getActiveState() as Number {
        if (_allPassed || _activeIndex < 0 || _activeIndex >= _stationStates.size()) {
            return STATE_PASSED;
        }
        return _stationStates[_activeIndex];
    }

    public function getActiveRemainMeters() as Float {
        return _activeRemain;
    }

    public function getStationState(index as Number) as Number {
        if (index < 0 || index >= _stationStates.size()) {
            return STATE_PASSED;
        }
        return _stationStates[index];
    }

    public function getStationCount() as Number {
        return _stations.size();
    }

    //! 重設所有站點回 pending（例如活動重設 onTimerReset 時呼叫）
    public function reset() as Void {
        var count = _stations.size();
        for (var i = 0; i < count; i++) {
            _stationStates[i] = STATE_PENDING;
            _alerted[i] = false;
        }
        _activeIndex = (count > 0) ? 0 : -1;
        _activeRemain = (count > 0) ? _stations[0].distanceMeters.toFloat() : 0.0f;
        _allPassed = (count == 0);
    }

    //! 依剩餘距離計算區段（與 iOS AidStationAlertEngine.band(for:) 相同）
    public function bandFor(remain as Float) as Number {
        if (remain > _preAlertTrigger) {
            return STATE_PENDING;
        }
        if (remain > _arrivingMeters) {
            return STATE_PRE_ALERT;
        }
        if (remain >= PASSED_METERS) {
            return STATE_ARRIVING;
        }
        return STATE_PASSED;
    }

    //! 每秒更新已跑距離；狀態單調遞進，GPS 小幅抖動不會重複觸發提醒。
    //! 若當前有效水站剛進入 PRE_ALERT / ARRIVING（且 remain > 0 且尚未提醒過），
    //! 或跨站切換至新水站時該站已位於 PRE_ALERT / ARRIVING（且 remain > 0 且尚未提醒過），回傳觸發事件。
    public function update(elapsedDistance as Float) as AidStationAlertEvent? {
        var count = _stations.size();
        if (count == 0) {
            _allPassed = true;
            _activeIndex = -1;
            _activeRemain = 0.0f;
            return null;
        }

        var dist = (elapsedDistance < 0.0f) ? 0.0f : elapsedDistance;
        var prevActiveIndex = _activeIndex;
        var prevActiveState = (prevActiveIndex >= 0 && prevActiveIndex < count)
            ? _stationStates[prevActiveIndex]
            : STATE_PASSED;

        for (var i = 0; i < count; i++) {
            var st = _stations[i];
            var remain = st.distanceMeters.toFloat() - dist;
            var prev = _stationStates[i];
            var target = bandFor(remain);

            if (target > prev) {
                _stationStates[i] = target;
            }
        }

        // 找出第一個尚未 passed 的水站作為目前顯示與跨站切換目標
        _activeIndex = -1;
        _allPassed = true;
        for (var j = 0; j < count; j++) {
            if (_stationStates[j] != STATE_PASSED) {
                _activeIndex = j;
                _activeRemain = _stations[j].distanceMeters.toFloat() - dist;
                _allPassed = false;
                break;
            }
        }

        if (_allPassed) {
            _activeRemain = 0.0f;
            return null;
        }

        var activeState = _stationStates[_activeIndex];
        var inAlertBand = (activeState == STATE_PRE_ALERT || activeState == STATE_ARRIVING);
        var switchedStation = (_activeIndex != prevActiveIndex);
        var enteredBand = (!switchedStation && activeState > prevActiveState);

        if (inAlertBand && _activeRemain > 0.0f && !_alerted[_activeIndex] && (switchedStation || enteredBand)) {
            _alerted[_activeIndex] = true;
            return new AidStationAlertEvent(_stations[_activeIndex], activeState, _activeRemain);
        }

        return null;
    }
}
