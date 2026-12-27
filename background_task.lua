-- Runs long jobs (syncing, updating) as a coroutine on KOReader's UI loop, with
-- a progress popup that can be tapped to stop the job.
--
-- Only one job runs at a time: two syncs working on the same book would both
-- create its rows.

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local logger = require("custom_logger")
local socket = require("socket")

-- KOReader only looks at taps and buttons once no task is due right now, so a
-- job that re-queues itself with nextTick() locks the user out until it ends.
-- A short delay lets input through between two steps.
local STEP_DELAY = 0.01
-- Redrawing an e-ink popup can take longer than the step it reports on.
local MIN_REDRAW_INTERVAL = 0.8

local PAUSED = {}

local Task = {}
Task.__index = Task

local active

local BackgroundTask = {}

function BackgroundTask.isBusy()
    return active ~= nil
end

-- Start func(task) in the background. on_crash(err) is called if it raises an
-- error. Returns false if another job is still running.
function BackgroundTask.run(func, on_crash)
    if active then return false end

    local task = setmetatable({}, Task)
    active = task
    local prevented_standby = pcall(UIManager.preventStandby, UIManager)

    local co = coroutine.create(func)
    function task.resume()
        local ok, delay = coroutine.resume(co, task)
        if coroutine.status(co) == "dead" then
            task:hide()
            active = nil
            if prevented_standby then pcall(UIManager.allowStandby, UIManager) end
            if not ok then
                logger.err("Crash: " .. debug.traceback(co, tostring(delay)))
                if on_crash then on_crash(delay) end
            end
        elseif delay ~= PAUSED then
            UIManager:scheduleIn(delay or STEP_DELAY, task.resume)
        end
    end
    UIManager:nextTick(task.resume)
    return true
end

function Task:hide()
    if self.popup then
        self.popup.dismiss_callback = nil  -- closed by us, not by a tap
        UIManager:close(self.popup)
        self.popup = nil
    end
end

function Task:show(text)
    self:hide()
    self.popup = InfoMessage:new{
        text = text,
        dismiss_callback = function()
            self.popup = nil
            self.tapped = true
        end,
    }
    self.shown_at = socket.gettime()
    UIManager:show(self.popup)
end

-- Ask whether to stop if the user tapped the popup away.
-- Returns false once the job should stop.
function Task:checkStop()
    if self.tapped then
        self.tapped = nil
        if self.stop_question and not self.stopped then
            UIManager:show(ConfirmBox:new{
                text = self.stop_question,
                ok_text = "Stop",
                ok_callback = function()
                    self.stopped = true
                    UIManager:nextTick(self.resume)
                end,
                cancel_text = "Continue",
                cancel_callback = function()
                    UIManager:nextTick(self.resume)
                end,
            })
            coroutine.yield(PAUSED)
        end
    end
    return not self.stopped
end

-- Show progress and let the UI catch up. Quick successive updates skip the
-- redraw unless `important`. Returns false if the job should stop.
function Task:step(text, important)
    if text and (important or not self.popup
            or socket.gettime() - self.shown_at >= MIN_REDRAW_INTERVAL) then
        self:show(text)
    end
    coroutine.yield()
    return self:checkStop()
end

-- Wait without blocking the UI. Returns false if the job should stop.
function Task:wait(seconds)
    while seconds > 0 do
        coroutine.yield(math.min(seconds, 1))
        if not self:checkStop() then return false end
        seconds = seconds - 1
    end
    return true
end

return BackgroundTask
