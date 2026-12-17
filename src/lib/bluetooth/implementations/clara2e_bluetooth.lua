---
--- Clara 2E-specific Bluetooth implementation.
--- Uses BlueZ like the Libra 2, but a cold start has to load the Wi-Fi driver
--- first (see NxpPower), so enabling runs in a subprocess.

local DbusAdapter = require("src/lib/bluetooth/dbus_adapter")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local KoboBluetooth = require("src/kobo_bluetooth")
local Libra2Bluetooth = require("src/lib/bluetooth/implementations/libra2_bluetooth")
local NetworkMgr = require("ui/network/manager")
local NxpPower = require("src/lib/bluetooth/nxp_power")
local Subprocess = require("src/lib/bluetooth/subprocess")
local UIManager = require("ui/uimanager")
local WmtPower = require("src/lib/bluetooth/wmt_power")
local _ = require("gettext")
local ffiutil = require("ffi/util")
local logger = require("logger")

local Clara2EBluetooth = Libra2Bluetooth:extend({})

--- Polls for the adapter after starting the subprocess: 80 s in total, longer
--- than everything the subprocess waits for taken together (old daemons 3 s,
--- firmware 10 s, hciattach 20 s, hci0 on D-Bus 5 s, D-Bus reply 25 s, plus the
--- pauses in between). A subprocess still running after the wait would work
--- against the Wi-Fi release and against the next attempt.
Clara2EBluetooth.BLUETOOTH_ENABLE_POLL_MILLISECONDS = 250
Clara2EBluetooth.BLUETOOTH_ENABLE_MAX_POLLS = 320

--- Set when unloading the Wi-Fi driver the plugin loaded failed; the next
--- enable tries again. Kept on the class, like KoboBluetooth.wifi_borrowed,
--- because the plugin can be closed and initialised again meanwhile.
Clara2EBluetooth.wifi_release_failed = false

---
--- Clara 2E devices are supported.
--- @return boolean True for Kobo Clara 2E devices
function Clara2EBluetooth:isDeviceSupported()
    return Device:isKobo() and Device.model == "Kobo_goldfinch"
end

---
--- Clara 2E-specific Bluetooth power-on logic.
--- Runs in a subprocess; the outcome is reported by _restoreWifiState once the
--- adapter is up or the wait is over. If KOReader is bringing Wi-Fi up itself,
--- waits for that, so that the driver is not loaded twice at the same time.
--- @param is_resume boolean True if called from resume context, false for manual turn-on
--- @param on_complete function Optional callback executed after Bluetooth enables
function Clara2EBluetooth:turnBluetoothOn(is_resume, on_complete)
    if is_resume == nil then
        is_resume = false
    end

    if not self:isDeviceSupported() then
        logger.warn("Clara2EBluetooth: Device not supported, cannot turn Bluetooth ON")

        UIManager:show(InfoMessage:new({
            text = _("Bluetooth not supported on this device"),
            timeout = 3,
        }))

        return
    end

    if self:isBluetoothEnabled() then
        logger.warn("Clara2EBluetooth: turn on Bluetooth was called while already on.")

        return
    end

    if self.enable_in_progress then
        local attempt = self.enable_attempt

        -- Asked for again after a Disable while the subprocess runs: just keep the attempt
        attempt.cancelled = false

        if on_complete then
            -- A connection asked for meanwhile is made once the adapter is up
            logger.info("Clara2EBluetooth: Bluetooth enable already in progress, callback kept for it")
            table.insert(attempt.callbacks, on_complete)
        else
            logger.warn("Clara2EBluetooth: Bluetooth enable already in progress, ignoring")
        end

        return
    end

    logger.info("Clara2EBluetooth: Turning Bluetooth ON (is_resume:", is_resume, ")")

    local attempt = {
        callbacks = { on_complete },
        cancelled = false,
        prevented_standby = false,
        started = false,
    }
    self.enable_in_progress = true
    self.enable_attempt = attempt

    -- The driver a failed release left behind is still the plugin's to unload
    if Clara2EBluetooth.wifi_release_failed then
        self:_releaseWifi()
    end

    -- A marker left by a KOReader that was killed meanwhile says nothing about Wi-Fi now
    NxpPower.clearWifiLoadedForBluetooth()
    Clara2EBluetooth.wifi_release_failed = false

    -- Still prevented after a turn-off that failed half-way; the calls are counted
    if not self.bluetooth_standby_prevented then
        UIManager:preventStandby()
        self.bluetooth_standby_prevented = true
        attempt.prevented_standby = true
    end

    UIManager:show(InfoMessage:new({
        text = _("Enabling Bluetooth…"),
        timeout = 2,
    }))

    local initial_wifi_was_on = NetworkMgr:isWifiOn()
    local wait_for_wifi = not initial_wifi_was_on and self:_isWifiBeingRestored(is_resume)

    if not initial_wifi_was_on and not wait_for_wifi then
        KoboBluetooth.setWifiBorrowed(true)
    end

    -- The callbacks may need Bluetooth and turn it on again: not after it was lost
    local function complete()
        if not self:isBluetoothEnabled() then
            return
        end

        for _, callback in ipairs(attempt.callbacks) do
            callback()
        end
    end

    -- Identifies the polls of this attempt (see _pollForBluetoothEnabledAndRestoreWifi)
    attempt.complete = complete

    local function enable()
        -- Disabled while queued or while waiting for Wi-Fi, or replaced by a newer attempt
        if self.enable_attempt ~= attempt then
            logger.dbg("Clara2EBluetooth: enable was cancelled before it started")

            return
        end

        attempt.started = true

        -- The Wi-Fi that was waited for may not have come up: the driver is loaded here then
        if not NetworkMgr:isWifiOn() then
            KoboBluetooth.setWifiBorrowed(true)
        end

        ffiutil.runInSubProcess(function()
            Subprocess.detachFromStorage()
            DbusAdapter.turnOn()
        end, false, true)

        self:_pollForBluetoothEnabledAndRestoreWifi(
            0,
            Clara2EBluetooth.BLUETOOTH_ENABLE_MAX_POLLS,
            Clara2EBluetooth.BLUETOOTH_ENABLE_POLL_MILLISECONDS,
            is_resume,
            initial_wifi_was_on,
            complete
        )
    end

    UIManager:tickAfterNext(function()
        if not wait_for_wifi then
            enable()

            return
        end

        self:_waitForWifiThen(0, enable)
    end)
end

---
--- Forgets the enable attempt in progress; its polls stop at the next run.
function Clara2EBluetooth:_endEnableAttempt()
    self.enable_in_progress = false
    self.enable_attempt = nil
end

---
--- Ends the polling of an attempt that is over: turnBluetoothOff cancelled it,
--- or a newer attempt replaced it. An attempt disabled while the subprocess was
--- running is turned off again as soon as the adapter is up.
--- See the base class for the parameters; the sixth is the attempt's callback.
function Clara2EBluetooth:_pollForBluetoothEnabledAndRestoreWifi(...)
    local attempt = self.enable_attempt

    if not self.enable_in_progress or not attempt or select(6, ...) ~= attempt.complete then
        logger.dbg("Clara2EBluetooth: enable was cancelled, polling stopped")

        return
    end

    if attempt.cancelled and self:isBluetoothEnabled() then
        logger.info("Clara2EBluetooth: Bluetooth came up after Disable was chosen, turning it off")
        self:_endEnableAttempt()
        Libra2Bluetooth.turnBluetoothOff(self, false)
        self:_releaseWifi()

        return
    end

    Libra2Bluetooth._pollForBluetoothEnabledAndRestoreWifi(self, ...)
end

---
--- Cancels an enable attempt before the adapter came up. If the subprocess has
--- not started yet, nothing is left to undo but the Wi-Fi and standby the
--- attempt took. A running subprocess cannot be stopped: the attempt is marked,
--- and the poll turns Bluetooth off once the adapter is up.
--- @param attempt table The attempt in progress
--- @param show_popup boolean Whether to show UI popup messages
function Clara2EBluetooth:_cancelEnable(attempt, show_popup)
    if attempt.started then
        logger.info("Clara2EBluetooth: Disable chosen while enabling, turning off once the adapter is up")
        attempt.cancelled = true
    else
        logger.info("Clara2EBluetooth: Disable chosen before the enable started, cancelling it")
        self:_endEnableAttempt()
        self:_releaseWifi()

        if attempt.prevented_standby and self.bluetooth_standby_prevented then
            UIManager:allowStandby()
            self.bluetooth_standby_prevented = false
        end
    end

    if show_popup ~= false then
        UIManager:show(InfoMessage:new({
            text = _("Bluetooth disabled"),
            timeout = 2,
        }))
    end
end

---
--- Turns Bluetooth off as on the Libra 2. An enable still in progress is
--- cancelled, whether the adapter is up already or not, so that it neither
--- blocks the next one nor reports a failure later.
--- @param show_popup boolean Whether to show UI popup messages
function Clara2EBluetooth:turnBluetoothOff(show_popup)
    if self.enable_in_progress and self:isDeviceSupported() and not self:isBluetoothEnabled() then
        self:_cancelEnable(self.enable_attempt, show_popup)

        return
    end

    Libra2Bluetooth.turnBluetoothOff(self, show_popup)

    -- Standby is prevented throughout an attempt: allowed means that it was turned off
    if self.enable_in_progress and not self.bluetooth_standby_prevented then
        self:_endEnableAttempt()
        self:_releaseWifi()
    end
end

---
--- Unloads the Wi-Fi driver if the plugin loaded it and nothing else has
--- started using Wi-Fi since. The marker is kept if unloading fails, and the
--- next enable tries again.
function Clara2EBluetooth:_releaseWifi()
    if NxpPower.wasWifiLoadedForBluetooth() then
        -- Not specific to MediaTek: looks at NetworkMgr and wpa_supplicant only
        local in_use, reason = WmtPower.isWifiInUse()

        if in_use then
            -- Whoever uses Wi-Fi now owns the driver
            logger.info("Clara2EBluetooth: leaving Wi-Fi on:", reason)
            NxpPower.clearWifiLoadedForBluetooth()
            Clara2EBluetooth.wifi_release_failed = false
        elseif NxpPower.releaseWifi() then
            NxpPower.clearWifiLoadedForBluetooth()
            Clara2EBluetooth.wifi_release_failed = false
        else
            logger.warn("Clara2EBluetooth: releasing Wi-Fi failed, the next enable tries again")
            Clara2EBluetooth.wifi_release_failed = true
        end
    end

    KoboBluetooth.setWifiBorrowed(false)
end

---
--- Ends an enable attempt: releases Wi-Fi and reports the outcome. If Bluetooth
--- does not survive the release, what the enable started is undone.
--- @param is_resume boolean Unused; kept for the base-class signature
--- @param initial_wifi_was_on boolean Unused; NxpPower remembers whether the plugin loaded the driver
--- @param is_enabled boolean True if the adapter came up, false if the wait timed out
function Clara2EBluetooth:_restoreWifiState(is_resume, initial_wifi_was_on, is_enabled) -- luacheck: ignore
    local cancelled = self.enable_attempt ~= nil and self.enable_attempt.cancelled

    self:_endEnableAttempt()
    self:_releaseWifi()

    if is_enabled and not self:isBluetoothEnabled() then
        logger.warn("Clara2EBluetooth: Bluetooth was lost while releasing Wi-Fi")
        is_enabled = false
        self:_cleanup(true)

        -- hciattach, bluetoothd and the chip power are still up
        if not DbusAdapter.turnOff() then
            -- As after a failed turn-off: the next enable starts over from there
            logger.warn("Clara2EBluetooth: Failed to stop the adapter, leaving standby prevented")
        elseif self.bluetooth_standby_prevented then
            UIManager:allowStandby()
            self.bluetooth_standby_prevented = false
        end
    end

    -- Disable was chosen while the subprocess ran, and the adapter never came up
    if cancelled and not is_enabled then
        logger.info("Clara2EBluetooth: cancelled enable is over")

        return
    end

    if not is_enabled then
        logger.warn("Clara2EBluetooth: Failed to turn ON")

        UIManager:show(InfoMessage:new({
            text = _("Failed to enable Bluetooth. Check device logs."),
            timeout = 3,
        }))

        return
    end

    logger.info("Clara2EBluetooth: Turned ON, standby prevented")

    UIManager:show(InfoMessage:new({
        text = _("Bluetooth enabled"),
        timeout = 2,
    }))

    self:emitBluetoothStateChangedEvent(true)
end

return Clara2EBluetooth
