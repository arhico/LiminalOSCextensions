-- The smallest script extension, a template for new ones (README: "Script extensions"): emits /scriptexample/tick <n>
-- once a second; /ext/scriptexample/reset starts the count again. Its settings are only logged when they change.

local ext = {
    id = "scriptexample",
    name = "Script example",
    tickMs = 1000,
    settings = {
        { id = "label", name = "Label", type = "text", default = "tick" },
        { id = "step", name = "Step", type = "number", min = 1, max = 10, default = 1 },
    },
}

local count , step , label = 0 , 1 , "tick"

function ext.start( settings )
    ext.settingsChanged( settings )
end

function ext.settingsChanged( settings )
    step , label = settings.step , settings.label
    print( "Settings: " .. losc.json.encode( settings ) )
end

function ext.receive( address , args )
    if address == "/reset" then
        count = 0
        print( "Count reset" )
    end
end

function ext.tick()
    losc.emit( "/scriptexample/" .. label , count )
    count = count + step
end

return ext
