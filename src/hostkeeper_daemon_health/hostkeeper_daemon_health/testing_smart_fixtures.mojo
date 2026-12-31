# =============================================================================
# testing_smart_fixtures.mojo -- the recorded `smartctl --json` outputs of the Rust tests, held as text.
# =============================================================================
#
# The files of crates/hostkeeper-daemon/tests/fixtures/smart/, one function each named by its file, byte for byte (closing newline included) (the BUCK `test_data` of the
# `smart` group stages none, so the tests read them from here). A test helper: no production module imports it.
# =============================================================================

def no_smart() -> String:
    """The recorded output `no_smart.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sdb"],"messages":[{"string":"SMART support is: Unavailable - device lacks SMART capability.","severity":"information"}],"exit_status":4},"device":{"name":"/dev/sdb","info_name":"/dev/sdb","type":"scsi","protocol":"SCSI"},"serial_number":"SN-VIRT-0001","smart_support":{"available":false}}
"""


def nvme_critical_warning() -> String:
    """The recorded output `nvme_critical_warning.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/nvme0n1"],"messages":[{"string":"SMART overall-health self-assessment test result: FAILED!","severity":"error"}],"exit_status":8},"device":{"name":"/dev/nvme0n1","info_name":"/dev/nvme0n1","type":"nvme","protocol":"NVMe"},"serial_number":"SN-NVME-0001","smart_status":{"passed":false,"nvme":{"value":4,"reliability_degraded":true}},"nvme_smart_health_information_log":{"critical_warning":4,"temperature":41,"available_spare":100,"available_spare_threshold":10,"percentage_used":3,"media_errors":0,"num_err_log_entries":12},"power_on_time":{"hours":9001}}
"""


def nvme_low_spare() -> String:
    """The recorded output `nvme_low_spare.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/nvme0n1"],"exit_status":0},"device":{"name":"/dev/nvme0n1","info_name":"/dev/nvme0n1","type":"nvme","protocol":"NVMe"},"serial_number":"SN-NVME-0001","smart_status":{"passed":true,"nvme":{"value":0}},"nvme_smart_health_information_log":{"critical_warning":0,"temperature":39,"available_spare":3,"available_spare_threshold":10,"percentage_used":97,"media_errors":0,"num_err_log_entries":0},"power_on_time":{"hours":9002}}
"""


def nvme_media_grown() -> String:
    """The recorded output `nvme_media_grown.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/nvme0n1"],"messages":[{"string":"Error Information Log has entries","severity":"information"}],"exit_status":64},"device":{"name":"/dev/nvme0n1","info_name":"/dev/nvme0n1","type":"nvme","protocol":"NVMe"},"serial_number":"SN-NVME-0001","smart_status":{"passed":true,"nvme":{"value":0}},"nvme_smart_health_information_log":{"critical_warning":0,"temperature":38,"available_spare":100,"available_spare_threshold":10,"percentage_used":2,"media_errors":7,"num_err_log_entries":7},"power_on_time":{"hours":9003}}
"""


def nvme_pass() -> String:
    """The recorded output `nvme_pass.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/nvme0n1"],"exit_status":0},"device":{"name":"/dev/nvme0n1","info_name":"/dev/nvme0n1","type":"nvme","protocol":"NVMe"},"model_name":"EXAMPLE NVME 3.84TB","serial_number":"SN-NVME-0001","smart_support":{"available":true,"enabled":true},"smart_status":{"passed":true,"nvme":{"value":0}},"nvme_smart_health_information_log":{"critical_warning":0,"temperature":38,"available_spare":100,"available_spare_threshold":10,"percentage_used":2,"data_units_read":81920000,"data_units_written":40960000,"power_cycles":41,"power_on_hours":9000,"unsafe_shutdowns":7,"media_errors":0,"num_err_log_entries":0},"power_on_time":{"hours":9000}}
"""


def open_failed() -> String:
    """The recorded output `open_failed.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sdb"],"messages":[{"string":"Smartctl open device: /dev/sdb failed: No such device","severity":"error"}],"exit_status":2}}
"""


def sas_grown() -> String:
    """The recorded output `sas_grown.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sdc"],"exit_status":0},"device":{"name":"/dev/sdc","info_name":"/dev/sdc","type":"scsi","protocol":"SCSI"},"serial_number":"SN-SAS-0001","smart_status":{"passed":true},"scsi_grown_defect_list":3,"power_on_time":{"hours":30000}}
"""


def sata_failing() -> String:
    """The recorded output `sata_failing.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sda"],"messages":[{"string":"SMART overall-health self-assessment test result: FAILED!","severity":"error"}],"exit_status":24},"device":{"name":"/dev/sda","info_name":"/dev/sda [SAT]","type":"sat","protocol":"ATA"},"model_name":"EXAMPLE HDD 4TB","serial_number":"SN-DISK-0001","smart_support":{"available":true,"enabled":true},"smart_status":{"passed":false},"ata_smart_attributes":{"revision":16,"table":[{"id":5,"name":"Reallocated_Sector_Ct","value":3,"worst":3,"thresh":36,"when_failed":"now","flags":{"value":51,"string":"PO--CK ","prefailure":true},"raw":{"value":1904,"string":"1904"}},{"id":197,"name":"Current_Pending_Sector","value":100,"worst":100,"thresh":0,"when_failed":"","flags":{"value":18,"string":"-O--C- "},"raw":{"value":16,"string":"16"}}]},"power_on_time":{"hours":40210}}
"""


def sata_pass() -> String:
    """The recorded output `sata_pass.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sda"],"exit_status":0},"device":{"name":"/dev/sda","info_name":"/dev/sda [SAT]","type":"sat","protocol":"ATA"},"model_name":"EXAMPLE SSD 960GB","serial_number":"SN-DISK-0001","firmware_version":"X1","user_capacity":{"blocks":1875385008,"bytes":960197124096},"smart_support":{"available":true,"enabled":true},"smart_status":{"passed":true},"ata_smart_attributes":{"revision":1,"table":[{"id":5,"name":"Reallocated_Sector_Ct","value":100,"worst":100,"thresh":10,"when_failed":"","flags":{"value":50,"string":"-O--CK ","prefailure":false},"raw":{"value":0,"string":"0"}},{"id":9,"name":"Power_On_Hours","value":99,"worst":99,"thresh":0,"when_failed":"","flags":{"value":50,"string":"-O--CK "},"raw":{"value":12000,"string":"12000"}},{"id":197,"name":"Current_Pending_Sector","value":100,"worst":100,"thresh":0,"when_failed":"","flags":{"value":50,"string":"-O--CK "},"raw":{"value":0,"string":"0"}}]},"power_on_time":{"hours":12000},"temperature":{"current":31}}
"""


def standby() -> String:
    """The recorded output `standby.json`."""
    return """{"json_format_version":[1,0],"smartctl":{"version":[7,4],"argv":["smartctl","--json=c","--nocheck=standby","--info","--health","--attributes","/dev/sdb"],"messages":[{"string":"Device is in STANDBY mode, exit(2)","severity":"information"}],"exit_status":2},"device":{"name":"/dev/sdb","info_name":"/dev/sdb [SAT]","type":"sat","protocol":"ATA"}}
"""
