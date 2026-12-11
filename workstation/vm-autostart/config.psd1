@{
    ManagedVms                  = @('AlmaServ', 'VaultServ', 'hub', 'EngineServ')
    VBoxManagePath              = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
    StopTimeoutSeconds          = 120
    StartTimeoutSeconds         = 300
    RetryIntervalSeconds        = 5
    StatusCallTimeoutSeconds    = 30
    ControlCallTimeoutSeconds   = 30
    StartCallTimeoutSeconds     = 30
    SaveStateCallTimeoutSeconds = 600
    NtfyBaseUrl                 = 'https://ntfy.tail4cf2f3.ts.net'
    PushRetryIntervalSeconds    = 15
    PushTimeoutSeconds          = 900
}
