// Virtual HID devices for FYONA's scanner checks (test machines only).
// What the lab writes as feature report 9 comes out as an input report.
#include <windows.h>
#include <wdf.h>
#include <hidport.h>

#define CONTROL_ID 9
#define CONTROL_SIZE 64
#define RING 4096

typedef struct { UCHAR len; UCHAR data[CONTROL_SIZE]; } REPORT;

typedef struct {
    ULONG kind;             // 1 HID POS scanner, 2 keyboard scanner, 3 keyboard,
                            // 4 one scanner that is both 1 and 2, 5 a second 1
    WDFDEVICE device;
    WDFQUEUE reads;
    WDFWAITLOCK lock;
    ULONG head, tail;
    REPORT ring[RING];
    HID_DESCRIPTOR hid;
    const UCHAR *report;
} LAB, *PLAB;
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(LAB, Ctx)

#define CONTROL_COLLECTION \
    0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01, 0x85, CONTROL_ID, 0x09, 0x02, \
    0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, CONTROL_SIZE, 0xB1, 0x02, 0xC0

// USB HID Point of Sale usage tables: bar code scanner, scanned data report.
static const UCHAR PosReport[] = {
    0x05, 0x8C, 0x09, 0x02, 0xA1, 0x01,
      0x09, 0x12, 0xA1, 0x02, 0x85, 0x02,
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08,
        0x95, 0x01, 0x05, 0x01, 0x09, 0x3B, 0x81, 0x02,             // byte count
        0x95, 0x01, 0x05, 0x8C, 0x09, 0xFB, 0x81, 0x02,             // AIM id 1
        0x09, 0xFC, 0x81, 0x02, 0x09, 0xFD, 0x81, 0x02,             // AIM id 2, 3
        0x95, 0x38, 0x09, 0xFE, 0x82, 0x02, 0x01,                   // decoded data
        0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x09, 0xFF, 0x81, 0x02, // continued
        0x95, 0x07, 0x81, 0x03,
      0xC0,
    0xC0,
    CONTROL_COLLECTION
};

static const UCHAR KeysReport[] = {
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x01,
      0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,
      0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
      0x95, 0x01, 0x75, 0x08, 0x81, 0x03,
      0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65,
      0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
    0xC0,
    CONTROL_COLLECTION
};

// Each label comes out of both collections.
static const UCHAR BothReport[] = {
    0x05, 0x8C, 0x09, 0x02, 0xA1, 0x01,
      0x09, 0x12, 0xA1, 0x02, 0x85, 0x02,
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08,
        0x95, 0x01, 0x05, 0x01, 0x09, 0x3B, 0x81, 0x02,             // byte count
        0x95, 0x01, 0x05, 0x8C, 0x09, 0xFB, 0x81, 0x02,             // AIM id 1
        0x09, 0xFC, 0x81, 0x02, 0x09, 0xFD, 0x81, 0x02,             // AIM id 2, 3
        0x95, 0x38, 0x09, 0xFE, 0x82, 0x02, 0x01,                   // decoded data
        0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x09, 0xFF, 0x81, 0x02, // continued
        0x95, 0x07, 0x81, 0x03,
      0xC0,
    0xC0,
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x01,
      0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,
      0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
      0x95, 0x01, 0x75, 0x08, 0x81, 0x03,
      0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65,
      0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
    0xC0,
    CONTROL_COLLECTION
};

DRIVER_INITIALIZE DriverEntry;
EVT_WDF_DRIVER_DEVICE_ADD EvtDeviceAdd;
EVT_WDF_IO_QUEUE_IO_DEVICE_CONTROL EvtControl;

static NTSTATUS Reply(WDFREQUEST request, const void *data, size_t size) {
    WDFMEMORY memory;
    size_t room = 0;
    NTSTATUS status = WdfRequestRetrieveOutputMemory(request, &memory);
    if (!NT_SUCCESS(status)) return status;
    WdfMemoryGetBuffer(memory, &room);
    if (room < size) return STATUS_INVALID_BUFFER_SIZE;
    status = WdfMemoryCopyFromBuffer(memory, 0, (PVOID)data, size);
    if (NT_SUCCESS(status)) WdfRequestSetInformation(request, size);
    return status;
}

// Gives waiting reads the reports, in order.
static void Pump(PLAB c) {
    WDFREQUEST read;
    WdfWaitLockAcquire(c->lock, NULL);
    while (c->head != c->tail &&
           NT_SUCCESS(WdfIoQueueRetrieveNextRequest(c->reads, &read))) {
        REPORT *r = &c->ring[c->head % RING];
        NTSTATUS status = Reply(read, r->data, r->len);
        if (NT_SUCCESS(status)) c->head++;
        WdfRequestComplete(read, status);
    }
    WdfWaitLockRelease(c->lock);
}

static NTSTATUS Feature(PLAB c, WDFREQUEST request) {
    WDFMEMORY in;
    size_t size = 0;
    const UCHAR *b;
    NTSTATUS status = WdfRequestRetrieveInputMemory(request, &in);
    if (!NT_SUCCESS(status)) return status;
    b = (const UCHAR *)WdfMemoryGetBuffer(in, &size);   // id, length, report
    if (size >= 2 && b[0] == CONTROL_ID && b[1] == 0xFF) {
        // Pulled out: Windows removes it at once, without asking programs.
        WdfRequestSetInformation(request, size);
        WdfDeviceSetFailed(c->device, WdfDeviceFailedNoRestart);
        return STATUS_SUCCESS;
    }
    if (size < 2 || b[0] != CONTROL_ID || b[1] == 0 || (size_t)b[1] + 2 > size)
        return STATUS_INVALID_PARAMETER;
    WdfWaitLockAcquire(c->lock, NULL);
    if (c->tail - c->head >= RING) {
        status = STATUS_DEVICE_BUSY;
    } else {
        REPORT *r = &c->ring[c->tail % RING];
        r->len = b[1];
        CopyMemory(r->data, b + 2, b[1]);
        c->tail++;
    }
    WdfWaitLockRelease(c->lock);
    if (NT_SUCCESS(status)) {
        WdfRequestSetInformation(request, size);
        Pump(c);
    }
    return status;
}

static NTSTATUS String(PLAB c, WDFREQUEST request) {
    static const PCWSTR product[] = {L"", L"FYONA Lab POS Device",
        L"FYONA Lab Barcode Scanner", L"FYONA Lab USB Keyboard",
        L"FYONA Lab Barcode Scanner Two Ways", L"FYONA Lab POS Device Two"};
    WDFMEMORY in;
    size_t size = 0;
    PCWSTR s;
    NTSTATUS status = WdfRequestRetrieveInputMemory(request, &in);
    if (!NT_SUCCESS(status)) return status;
    PULONG id = (PULONG)WdfMemoryGetBuffer(in, &size);
    if (size < sizeof(ULONG)) return STATUS_INVALID_BUFFER_SIZE;
    switch (*id & 0xFFFF) {
        case HID_STRING_ID_IPRODUCT: s = product[c->kind]; break;
        case HID_STRING_ID_IMANUFACTURER: s = L"FYONA Lab"; break;
        default: s = L"1"; break;
    }
    return Reply(request, s, (wcslen(s) + 1) * sizeof(WCHAR));
}

VOID EvtControl(WDFQUEUE queue, WDFREQUEST request, size_t out, size_t in, ULONG code) {
    PLAB c = Ctx(WdfIoQueueGetDevice(queue));
    NTSTATUS status;
    UNREFERENCED_PARAMETER(out);
    UNREFERENCED_PARAMETER(in);
    switch (code) {
        case IOCTL_HID_GET_DEVICE_DESCRIPTOR:
            status = Reply(request, &c->hid, c->hid.bLength);
            break;
        case IOCTL_HID_GET_DEVICE_ATTRIBUTES: {
            HID_DEVICE_ATTRIBUTES a = {0};
            a.Size = sizeof(a);
            // 0xF1DA is nobody's: the app must not know the maker.
            a.VendorID = 0xF1DA;
            a.ProductID = (USHORT)c->kind;
            a.VersionNumber = 1;
            status = Reply(request, &a, sizeof(a));
            break;
        }
        case IOCTL_HID_GET_REPORT_DESCRIPTOR:
            status = Reply(request, c->report, c->hid.DescriptorList[0].wReportLength);
            break;
        case IOCTL_HID_READ_REPORT:
            status = WdfRequestForwardToIoQueue(request, c->reads);
            if (NT_SUCCESS(status)) {
                Pump(c);
                return;
            }
            break;
        case IOCTL_UMDF_HID_SET_FEATURE:
            status = Feature(c, request);
            break;
        case IOCTL_HID_GET_STRING:
            status = String(c, request);
            break;
        default:
            status = STATUS_NOT_IMPLEMENTED;
            break;
    }
    WdfRequestComplete(request, status);
}

NTSTATUS EvtDeviceAdd(WDFDRIVER driver, PWDFDEVICE_INIT init) {
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_IO_QUEUE_CONFIG config;
    WDFDEVICE device;
    WDFKEY key;
    PLAB c;
    size_t size;
    NTSTATUS status;
    DECLARE_CONST_UNICODE_STRING(name, L"Kind");
    UNREFERENCED_PARAMETER(driver);

    WdfFdoInitSetFilter(init);
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&attributes, LAB);
    status = WdfDeviceCreate(&init, &attributes, &device);
    if (!NT_SUCCESS(status)) return status;
    c = Ctx(device);
    c->device = device;
    c->kind = 1;
    if (NT_SUCCESS(WdfDeviceOpenRegistryKey(device, PLUGPLAY_REGKEY_DEVICE, KEY_READ,
                                            WDF_NO_OBJECT_ATTRIBUTES, &key))) {
        WdfRegistryQueryULong(key, &name, &c->kind);
        WdfRegistryClose(key);
    }
    if (c->kind < 1 || c->kind > 5) return STATUS_INVALID_PARAMETER;
    switch (c->kind) {
        case 1: case 5: c->report = PosReport; size = sizeof(PosReport); break;
        case 4: c->report = BothReport; size = sizeof(BothReport); break;
        default: c->report = KeysReport; size = sizeof(KeysReport); break;
    }
    c->hid.bLength = sizeof(HID_DESCRIPTOR);
    c->hid.bDescriptorType = 0x21;
    c->hid.bcdHID = 0x0111;
    c->hid.bNumDescriptors = 1;
    c->hid.DescriptorList[0].bReportType = 0x22;
    c->hid.DescriptorList[0].wReportLength = (USHORT)size;

    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = device;
    status = WdfWaitLockCreate(&attributes, &c->lock);
    if (!NT_SUCCESS(status)) return status;
    WDF_IO_QUEUE_CONFIG_INIT(&config, WdfIoQueueDispatchManual);
    status = WdfIoQueueCreate(device, &config, WDF_NO_OBJECT_ATTRIBUTES, &c->reads);
    if (!NT_SUCCESS(status)) return status;
    WDF_IO_QUEUE_CONFIG_INIT_DEFAULT_QUEUE(&config, WdfIoQueueDispatchParallel);
    config.EvtIoDeviceControl = EvtControl;
    return WdfIoQueueCreate(device, &config, WDF_NO_OBJECT_ATTRIBUTES, WDF_NO_HANDLE);
}

NTSTATUS DriverEntry(PDRIVER_OBJECT object, PUNICODE_STRING path) {
    WDF_DRIVER_CONFIG config;
    WDF_DRIVER_CONFIG_INIT(&config, EvtDeviceAdd);
    return WdfDriverCreate(object, path, WDF_NO_OBJECT_ATTRIBUTES, &config, WDF_NO_HANDLE);
}
