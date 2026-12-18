// mactouchpump.c - KMDF lower filter on the Magic Trackpad 2's HID mouse collection devnode
// (HID\{00001124-...}_VID&0001004c_PID&0265&Col01), i.e. below mouhid and above the
// collection PDO.
//
// Why this position: the inbox stack enumerates the pad in mouse mode. hidclass (linked into
// hidbth.sys) handles IOCTL_HID_READ_REPORT / SET_FEATURE itself and drops report 0x31 (not
// in the device's descriptor) and refuses feature report 0xF1 (not declared).  The reference
// drivers (imbushuo/mac-precision-touchpad, vitoplantamura/MagicTrackpad2ForWindows) patch
// the HID transport driver object's IRP_MJ_INTERNAL_DEVICE_CONTROL entry with the handler
// saved in the HID class driver extension (the "detour"), after which requests sent directly
// to the collection PDO reach the transport minidriver unfiltered:
//   - IOCTL_HID_SET_FEATURE with HID_XFER_PACKET in Irp->UserBuffer sends feature report
//     F1 02 01, which switches the pad to multitouch mode (then it streams 0x31 reports);
//   - IOCTL_HID_READ_REPORT returns the raw transport reports (variable length:
//     0x31 + 3 header bytes + N * 9-byte touch records).
//
// The filter therefore:
//   1. applies the detour (once, when the device starts);
//   2. sends F1 02 01, retried every 2 s until acknowledged;
//   3. runs its own continuous IOCTL_HID_READ_REPORT pump against the collection PDO and
//      copies every 0x31 report (with its actual length) to user mode;
//   4. forwards whatever mouhid sends through the filter to the PDO unchanged (the pad still
//      works as a plain mouse before the mode switch; once switched the 0x31 reports are
//      meaningless to mouhid so the pad no longer moves the cursor by itself).
//
// User mode talks to a control device, not to the filtered devnode:
//   \\.\mactouchpump  (or NT path \??\mactouchpump)
//   ReadFile  -> one raw report per call (buffer >= 256 bytes)
//   IOCTL_MACTOUCH_GET_STATE (0x222000) -> MACTOUCH_DIAG
//
// Diagnostics: registry breadcrumbs HKLM\SYSTEM\CurrentControlSet\Services\mactouchpump\Dnn.

#include <ntddk.h>
#include <wdf.h>
#include <hidport.h>

#define IOCTL_MACTOUCH_GET_STATE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_MACTOUCH_READ_FRAME CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS)

#define MODE_SWITCH_RETRY_SEC    2
#define MODE_SWITCH_TIMEOUT_SEC  8
#define READ_BUFFER_SIZE         256

#define BT_REPORT_TOUCH          0x31
#define BT_REPORT_HEADER_LEN     4
#define BT_REPORT_FINGER_LEN     9

// ---------------------------------------------------------------------------------------
// HID class driver extension layout (undocumented, same definition the reference drivers
// use; see imbushuo/mac-precision-touchpad AmtPtpHidFilter/include/Hac.h).
// ---------------------------------------------------------------------------------------
typedef struct _IO_CLIENT_EXTENSION {
    struct _IO_CLIENT_EXTENSION *NextExtension;
    PVOID ClientIdentificationAddress;
} IO_CLIENT_EXTENSION, *PIO_CLIENT_EXTENSION;

typedef struct _HIDCLASS_DRIVER_EXTENSION {
    PDRIVER_OBJECT      MinidriverObject;
    UNICODE_STRING      RegistryPath;
    ULONG               DeviceExtensionSize;
    PDRIVER_DISPATCH    MajorFunction[IRP_MJ_MAXIMUM_FUNCTION + 1];
    PDRIVER_ADD_DEVICE  AddDevice;
    PDRIVER_UNLOAD      DriverUnload;
    LONG                ReferenceCount;
    LIST_ENTRY          ListEntry;
    BOOLEAN             DevicesArePolled;
} HIDCLASS_DRIVER_EXTENSION, *PHIDCLASS_DRIVER_EXTENSION;

typedef struct _DRIVER_EXTENSION_EXT {
    struct _DRIVER_OBJECT *DriverObject;
    PDRIVER_ADD_DEVICE AddDevice;
    ULONG Count;
    UNICODE_STRING ServiceKeyName;
    PIO_CLIENT_EXTENSION IoClientExtension;
} DRIVER_EXTENSION_EXT, *PDRIVER_EXTENSION_EXT;

extern NTKERNELAPI PDEVICE_OBJECT IoGetLowerDeviceObject(_In_ PDEVICE_OBJECT DeviceObject);

// ---------------------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------------------
typedef struct _MACTOUCH_DIAG {
    LONG ModeSwitched;
    LONG ConfigureAttempts;
    LONG LastModeSwitchStatus;
    LONG CntInternal;
    LONG CntDelivered;
    LONG CntDropped;
    LONG CntDefault;
    LONG CntDeviceControl;
    LONG IoctlCount;
    LONG IoctlLog[16];
    LONG DetourResult;
    LONG FwdCount;
    LONG FwdFailCount;
    LONG FwdLastStatus;
    LONG TransportSent;
    LONG TransportDone;
    LONG TransportFailed;
    LONG TransportNonTouch;
    LONG TransportOutstanding;
    LONG ClientIdFirst4;
    LONG OldDispatchLow;
    LONG NewDispatchLow;
    LONG ForwardSendOk;
    LONG TransportLastStatus;
    LONG CntRead;
    LONG ReadFwdStatus;
} MACTOUCH_DIAG, *PMACTOUCH_DIAG;

typedef struct _PUMP_STATE {
    WDFDEVICE       FilterDevice;
    WDFDEVICE       ControlDevice;
    WDFQUEUE        RawReadQueue;
    WDFTIMER        RetryTimer;
    WDFWORKITEM     ReadWorker;
    WDFIOTARGET     LowerTarget;
    PDEVICE_OBJECT  WdmDeviceObject;

    volatile LONG   Configured;          // device started, pump may run
    volatile LONG   DetourDone;
    volatile LONG   ModeSwitched;
    volatile LONG   ConfigureAttempts;
    volatile LONG   LastModeSwitchStatus;
    volatile LONG   DetourResult;        // 0 ok, >0 step that failed, -1 not run yet

    volatile LONG   CntInternal;
    volatile LONG   CntDelivered;
    volatile LONG   CntDropped;
    volatile LONG   CntDefault;
    volatile LONG   CntDeviceControl;
    volatile LONG   IoctlCount;
    volatile LONG   IoctlLog[16];

    volatile LONG   FwdCount;
    volatile LONG   FwdFailCount;
    volatile LONG   FwdLastStatus;

    volatile LONG   TransportSent;
    volatile LONG   TransportDone;
    volatile LONG   TransportFailed;
    volatile LONG   TransportNonTouch;
    volatile LONG   TransportOutstanding;

    LONG            ClientIdFirst4;
    LONGLONG        OldDispatch;
    LONGLONG        NewDispatch;
    volatile LONG   ForwardSendOk;
    volatile LONG   TransportLastStatus;
    volatile LONG   CntRead;
    volatile LONG   ReadFwdStatus;
} PUMP_STATE;

static PUMP_STATE g_Pump;

typedef struct _READ_REQ_CONTEXT {
    PUCHAR Buffer;
} READ_REQ_CONTEXT, *PREAD_REQ_CONTEXT;
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(READ_REQ_CONTEXT, ReadReqGetContext)

DRIVER_INITIALIZE DriverEntry;
EVT_WDF_DRIVER_DEVICE_ADD PumpEvtDeviceAdd;
EVT_WDF_DEVICE_SELF_MANAGED_IO_INIT PumpEvtSelfManagedIoInit;
EVT_WDF_DEVICE_SELF_MANAGED_IO_RESTART PumpEvtSelfManagedIoRestart;
EVT_WDF_DEVICE_SELF_MANAGED_IO_CLEANUP PumpEvtSelfManagedIoCleanup;
EVT_WDF_DEVICE_D0_EXIT PumpEvtD0Exit;
EVT_WDF_IO_QUEUE_IO_INTERNAL_DEVICE_CONTROL PumpEvtInternalDeviceControl;
EVT_WDF_IO_QUEUE_IO_DEVICE_CONTROL PumpEvtIoDeviceControl;
EVT_WDF_IO_QUEUE_IO_DEFAULT PumpEvtIoDefault;
EVT_WDF_IO_QUEUE_IO_READ PumpEvtControlIoRead;
EVT_WDF_IO_QUEUE_IO_DEVICE_CONTROL PumpEvtControlIoDeviceControl;
EVT_WDF_TIMER PumpEvtRetryTimer;
EVT_WDF_WORKITEM PumpEvtReadWorker;
EVT_WDF_OBJECT_CONTEXT_CLEANUP PumpEvtDriverCleanup;

// ---------------------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------------------
static VOID
PumpDebug(ULONG Slot, LONG Value)
/* Registry breadcrumb: HKLM\SYSTEM\CurrentControlSet\Services\mactouchpump\Dnn. */
{
    WCHAR name[8];
    LONG v = Value;
    name[0] = L'D';
    name[1] = (WCHAR)(L'0' + ((Slot / 10) % 10));
    name[2] = (WCHAR)(L'0' + (Slot % 10));
    name[3] = 0;
    RtlWriteRegistryValue(RTL_REGISTRY_SERVICES, L"mactouchpump2", name, REG_DWORD, &v, sizeof(v));
}

static VOID
PumpDumpCounters(VOID)
/* Called from the passive-level timer/worker so the registry writes are safe. */
{
    ULONG i;
    PumpDebug(20, g_Pump.CntInternal);
    PumpDebug(21, g_Pump.ConfigureAttempts);
    PumpDebug(22, g_Pump.CntDelivered);
    PumpDebug(23, g_Pump.CntDropped);
    PumpDebug(24, g_Pump.CntDefault);
    PumpDebug(25, g_Pump.CntDeviceControl);
    PumpDebug(26, g_Pump.IoctlCount);
    PumpDebug(27, g_Pump.LastModeSwitchStatus);
    PumpDebug(28, g_Pump.DetourResult);
    PumpDebug(29, g_Pump.ModeSwitched);
    PumpDebug(30, g_Pump.LowerTarget != NULL ? 1 : 0);
    for (i = 0; i < 16; i++) {
        PumpDebug(31 + i, g_Pump.IoctlLog[i]);
    }
    PumpDebug(50, g_Pump.FwdCount);
    PumpDebug(51, g_Pump.FwdFailCount);
    PumpDebug(52, g_Pump.FwdLastStatus);
    PumpDebug(53, g_Pump.TransportSent);
    PumpDebug(54, g_Pump.TransportDone);
    PumpDebug(55, g_Pump.TransportFailed);
    PumpDebug(56, g_Pump.TransportNonTouch);
    PumpDebug(57, g_Pump.TransportOutstanding);
    PumpDebug(58, g_Pump.ClientIdFirst4);
    PumpDebug(59, (LONG)(g_Pump.OldDispatch & 0xFFFFFFFF));
    PumpDebug(60, (LONG)(g_Pump.NewDispatch & 0xFFFFFFFF));
}

static VOID
PumpLogIoctl(_In_ ULONG IoControlCode)
{
    LONG index = InterlockedIncrement(&g_Pump.IoctlCount) - 1;
    if (index < 16) {
        g_Pump.IoctlLog[index] = (LONG)IoControlCode;
    }
}

// ---------------------------------------------------------------------------------------
// Detour: patch the transport driver object's internal-device-control dispatch
// ---------------------------------------------------------------------------------------
static LONG
PumpDetour(VOID)
{
    PDEVICE_OBJECT lower;
    PDRIVER_OBJECT driverObject;
    PIO_CLIENT_EXTENSION clientExtension;
    PHIDCLASS_DRIVER_EXTENSION classExtension;

    if (g_Pump.WdmDeviceObject == NULL) {
        return 1;
    }
    lower = IoGetLowerDeviceObject(g_Pump.WdmDeviceObject);
    if (lower == NULL) {
        return 2;
    }
    driverObject = lower->DriverObject;
    if (driverObject == NULL) {
        ObDereferenceObject(lower);
        return 3;
    }
    if (driverObject->DriverExtension == NULL) {
        ObDereferenceObject(lower);
        return 4;
    }
    clientExtension = ((PDRIVER_EXTENSION_EXT)driverObject->DriverExtension)->IoClientExtension;
    if (clientExtension == NULL) {
        ObDereferenceObject(lower);
        return 5;
    }
    if (clientExtension->ClientIdentificationAddress != NULL) {
        RtlCopyMemory(&g_Pump.ClientIdFirst4, clientExtension->ClientIdentificationAddress, sizeof(LONG));
    }
    if (clientExtension->ClientIdentificationAddress == NULL ||
        strncmp("HIDCLASS", (const char *)clientExtension->ClientIdentificationAddress, 9) != 0) {
        ObDereferenceObject(lower);
        return 6;
    }

    classExtension = (PHIDCLASS_DRIVER_EXTENSION)(clientExtension + 1);
    g_Pump.OldDispatch = (LONGLONG)(ULONG_PTR)driverObject->MajorFunction[IRP_MJ_INTERNAL_DEVICE_CONTROL];
    g_Pump.NewDispatch = (LONGLONG)(ULONG_PTR)classExtension->MajorFunction[IRP_MJ_INTERNAL_DEVICE_CONTROL];
    driverObject->MajorFunction[IRP_MJ_INTERNAL_DEVICE_CONTROL] =
        classExtension->MajorFunction[IRP_MJ_INTERNAL_DEVICE_CONTROL];

    ObDereferenceObject(lower);
    return 0;
}

// ---------------------------------------------------------------------------------------
// Mode switch
// ---------------------------------------------------------------------------------------
static NTSTATUS
PumpSendModeSwitch(VOID)
/* Sends feature report F1 02 01 to the collection PDO.  The HID minidriver protocol passes
   a HID_XFER_PACKET in Irp->UserBuffer, so packet and report bytes live in one buffer. */
{
    NTSTATUS status;
    WDFREQUEST request = NULL;
    WDFMEMORY memory;
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_REQUEST_SEND_OPTIONS options;
    UCHAR buffer[sizeof(HID_XFER_PACKET) + 4];
    PHID_XFER_PACKET packet = (PHID_XFER_PACKET)buffer;
    PIRP irp;
    WDFIOTARGET target = g_Pump.LowerTarget;

    if (target == NULL) {
        return STATUS_DEVICE_NOT_CONNECTED;
    }

    RtlZeroMemory(buffer, sizeof(buffer));
    packet->reportId = 0xF1;
    packet->reportBufferLen = 3;
    packet->reportBuffer = buffer + sizeof(HID_XFER_PACKET);
    packet->reportBuffer[0] = 0xF1;
    packet->reportBuffer[1] = 0x02;
    packet->reportBuffer[2] = 0x01;

    status = WdfRequestCreate(WDF_NO_OBJECT_ATTRIBUTES, target, &request);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = request;
    status = WdfMemoryCreatePreallocated(&attributes, buffer, sizeof(buffer), &memory);
    if (!NT_SUCCESS(status)) {
        WdfObjectDelete(request);
        return status;
    }

    status = WdfIoTargetFormatRequestForInternalIoctl(
        target, request, IOCTL_HID_SET_FEATURE, memory, NULL, NULL, NULL);
    if (!NT_SUCCESS(status)) {
        WdfObjectDelete(request);
        return status;
    }

    irp = WdfRequestWdmGetIrp(request);
    irp->UserBuffer = buffer;

    WDF_REQUEST_SEND_OPTIONS_INIT(&options,
        WDF_REQUEST_SEND_OPTION_SYNCHRONOUS | WDF_REQUEST_SEND_OPTION_TIMEOUT);
    WDF_REQUEST_SEND_OPTIONS_SET_TIMEOUT(&options, WDF_REL_TIMEOUT_IN_SEC(MODE_SWITCH_TIMEOUT_SEC));

    WdfRequestSend(request, target, &options);
    status = WdfRequestGetStatus(request);

    WdfObjectDelete(request);
    return status;
}

static VOID PumpEnsureRead(VOID);

static VOID
PumpTryConfigure(VOID)
{
    NTSTATUS status;

    if (InterlockedCompareExchange(&g_Pump.ModeSwitched, 0, 0) != 0) {
        return;
    }
    InterlockedIncrement(&g_Pump.ConfigureAttempts);
    status = PumpSendModeSwitch();
    g_Pump.LastModeSwitchStatus = status;
    if (NT_SUCCESS(status)) {
        InterlockedExchange(&g_Pump.ModeSwitched, 1);
    }
}

// ---------------------------------------------------------------------------------------
// User-mode delivery
// ---------------------------------------------------------------------------------------
static VOID
PumpDeliverReport(
    _In_reads_bytes_(Length) PUCHAR Report,
    _In_ size_t Length
    )
{
    WDFREQUEST readRequest = NULL;
    PVOID output = NULL;
    size_t outputLength = 0;
    NTSTATUS status;

    if (g_Pump.RawReadQueue == NULL ||
        !NT_SUCCESS(WdfIoQueueRetrieveNextRequest(g_Pump.RawReadQueue, &readRequest))) {
        InterlockedIncrement(&g_Pump.CntDropped);
        return;
    }

    status = WdfRequestRetrieveOutputBuffer(readRequest, 0, &output, &outputLength);
    if (!NT_SUCCESS(status)) {
        WdfRequestComplete(readRequest, status);
        return;
    }
    if (outputLength < Length) {
        WdfRequestComplete(readRequest, STATUS_BUFFER_TOO_SMALL);
        return;
    }

    RtlCopyMemory(output, Report, Length);
    InterlockedIncrement(&g_Pump.CntDelivered);
    WdfRequestCompleteWithInformation(readRequest, STATUS_SUCCESS, (ULONG_PTR)Length);
}

// ---------------------------------------------------------------------------------------
// Transport read pump
// ---------------------------------------------------------------------------------------
static VOID
PumpTransportReadComplete(
    _In_ WDFREQUEST Request,
    _In_ WDFIOTARGET Target,
    _In_ PWDF_REQUEST_COMPLETION_PARAMS Params,
    _In_ WDFCONTEXT Context
    )
{
    READ_REQ_CONTEXT *ctx = ReadReqGetContext(Request);
    NTSTATUS status = Params->IoStatus.Status;
    ULONG_PTR information = Params->IoStatus.Information;

    UNREFERENCED_PARAMETER(Target);
    UNREFERENCED_PARAMETER(Context);

    InterlockedIncrement(&g_Pump.TransportDone);
    g_Pump.TransportLastStatus = status;

    if (NT_SUCCESS(status) && information >= BT_REPORT_HEADER_LEN && ctx->Buffer != NULL &&
        ctx->Buffer[0] == BT_REPORT_TOUCH &&
        ((information - BT_REPORT_HEADER_LEN) % BT_REPORT_FINGER_LEN) == 0) {
        PumpDeliverReport(ctx->Buffer, (size_t)information);
    } else if (!NT_SUCCESS(status)) {
        InterlockedIncrement(&g_Pump.TransportFailed);
    } else {
        InterlockedIncrement(&g_Pump.TransportNonTouch);
    }

    InterlockedDecrement(&g_Pump.TransportOutstanding);
    WdfObjectDelete(Request);

    // Next read is issued from the passive worker (this completion can be at DISPATCH_LEVEL).
    if (InterlockedCompareExchange(&g_Pump.Configured, 0, 0) != 0 && g_Pump.ReadWorker != NULL) {
        WdfWorkItemEnqueue(g_Pump.ReadWorker);
    }
}

static VOID
PumpIssueRead(VOID)
{
    NTSTATUS status;
    WDFREQUEST request = NULL;
    WDFMEMORY memory = NULL;
    PVOID buffer = NULL;
    WDF_OBJECT_ATTRIBUTES attributes;
    WDFIOTARGET target = g_Pump.LowerTarget;
    READ_REQ_CONTEXT *ctx;

    if (target == NULL || g_Pump.DetourResult != 0) {
        return;
    }
    if (InterlockedCompareExchange(&g_Pump.Configured, 0, 0) == 0) {
        return;
    }

    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&attributes, READ_REQ_CONTEXT);
    status = WdfRequestCreate(&attributes, target, &request);
    if (!NT_SUCCESS(status)) {
        InterlockedIncrement(&g_Pump.TransportFailed);
        return;
    }

    // memory is freed together with the request
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = request;
    status = WdfMemoryCreate(&attributes, NonPagedPoolNx, 'PtcM', READ_BUFFER_SIZE, &memory, &buffer);
    if (!NT_SUCCESS(status)) {
        WdfObjectDelete(request);
        InterlockedIncrement(&g_Pump.TransportFailed);
        return;
    }

    ctx = ReadReqGetContext(request);
    ctx->Buffer = (PUCHAR)buffer;

    status = WdfIoTargetFormatRequestForInternalIoctl(
        target, request, IOCTL_HID_READ_REPORT, NULL, NULL, memory, NULL);
    if (!NT_SUCCESS(status)) {
        WdfObjectDelete(request);
        InterlockedIncrement(&g_Pump.TransportFailed);
        return;
    }

    WdfRequestSetCompletionRoutine(request, PumpTransportReadComplete, NULL);

    InterlockedIncrement(&g_Pump.TransportSent);
    InterlockedIncrement(&g_Pump.TransportOutstanding);
    if (!WdfRequestSend(request, target, WDF_NO_SEND_OPTIONS)) {
        InterlockedDecrement(&g_Pump.TransportOutstanding);
        InterlockedIncrement(&g_Pump.TransportFailed);
        WdfObjectDelete(request);
        return;
    }
}

static VOID
PumpEnsureRead(VOID)
{
    if (InterlockedCompareExchange(&g_Pump.Configured, 0, 0) == 0) {
        return;
    }
    if (InterlockedCompareExchange(&g_Pump.TransportOutstanding, 0, 0) == 0) {
        PumpIssueRead();
    }
}

// ---------------------------------------------------------------------------------------
// Queue handlers for the filtered devnode (mouhid is above us, the collection PDO below)
// ---------------------------------------------------------------------------------------
VOID
PumpEvtInternalDeviceControl(
    _In_ WDFQUEUE Queue,
    _In_ WDFREQUEST Request,
    _In_ size_t OutputBufferLength,
    _In_ size_t InputBufferLength,
    _In_ ULONG IoControlCode
    )
{
    WDFIOTARGET target = g_Pump.LowerTarget;
    WDF_REQUEST_SEND_OPTIONS sendOptions;
    LONG status;

    UNREFERENCED_PARAMETER(Queue);
    UNREFERENCED_PARAMETER(OutputBufferLength);
    UNREFERENCED_PARAMETER(InputBufferLength);

    InterlockedIncrement(&g_Pump.CntInternal);
    PumpLogIoctl(IoControlCode);

    if (target == NULL) {
        WdfRequestComplete(Request, STATUS_DEVICE_NOT_CONNECTED);
        return;
    }

    WdfRequestFormatRequestUsingCurrentType(Request);
    WDF_REQUEST_SEND_OPTIONS_INIT(&sendOptions, WDF_REQUEST_SEND_OPTION_SEND_AND_FORGET);
    if (!WdfRequestSend(Request, target, &sendOptions)) {
        status = WdfRequestGetStatus(Request);
        g_Pump.ForwardSendOk = 0;
        InterlockedIncrement(&g_Pump.FwdFailCount);
        g_Pump.FwdLastStatus = status;
        WdfRequestComplete(Request, status);
    } else {
        g_Pump.ForwardSendOk = 1;
        InterlockedIncrement(&g_Pump.FwdCount);
    }
}

VOID
PumpEvtIoDeviceControl(
    _In_ WDFQUEUE Queue,
    _In_ WDFREQUEST Request,
    _In_ size_t OutputBufferLength,
    _In_ size_t InputBufferLength,
    _In_ ULONG IoControlCode
    )
{
    WDFIOTARGET target = g_Pump.LowerTarget;
    WDF_REQUEST_SEND_OPTIONS sendOptions;
    LONG status;

    UNREFERENCED_PARAMETER(Queue);
    UNREFERENCED_PARAMETER(OutputBufferLength);
    UNREFERENCED_PARAMETER(InputBufferLength);

    InterlockedIncrement(&g_Pump.CntDeviceControl);
    PumpLogIoctl(IoControlCode);

    if (target == NULL) {
        WdfRequestComplete(Request, STATUS_DEVICE_NOT_CONNECTED);
        return;
    }

    WdfRequestFormatRequestUsingCurrentType(Request);
    WDF_REQUEST_SEND_OPTIONS_INIT(&sendOptions, WDF_REQUEST_SEND_OPTION_SEND_AND_FORGET);
    if (!WdfRequestSend(Request, target, &sendOptions)) {
        status = WdfRequestGetStatus(Request);
        g_Pump.ForwardSendOk = 0;
        InterlockedIncrement(&g_Pump.FwdFailCount);
        g_Pump.FwdLastStatus = status;
        WdfRequestComplete(Request, status);
    } else {
        g_Pump.ForwardSendOk = 1;
        InterlockedIncrement(&g_Pump.FwdCount);
    }
}

VOID
PumpEvtIoDefault(
    _In_ WDFQUEUE Queue,
    _In_ WDFREQUEST Request
    )
{
    WDF_REQUEST_PARAMETERS parameters;
    WDFIOTARGET target = g_Pump.LowerTarget;
    WDF_REQUEST_SEND_OPTIONS sendOptions;
    LONG status;

    UNREFERENCED_PARAMETER(Queue);

    WDF_REQUEST_PARAMETERS_INIT(&parameters);
    WdfRequestGetParameters(Request, &parameters);
    InterlockedIncrement(&g_Pump.CntDefault);

    if (parameters.Type == WdfRequestTypeCreate ||
        parameters.Type == WdfRequestTypeClose ||
        parameters.Type == WdfRequestTypeCleanup) {
        WdfRequestComplete(Request, STATUS_SUCCESS);
        return;
    }

    if (target == NULL) {
        WdfRequestComplete(Request, STATUS_UNSUCCESSFUL);
        return;
    }

    WdfRequestFormatRequestUsingCurrentType(Request);
    WDF_REQUEST_SEND_OPTIONS_INIT(&sendOptions, WDF_REQUEST_SEND_OPTION_SEND_AND_FORGET);
    if (!WdfRequestSend(Request, target, &sendOptions)) {
        status = WdfRequestGetStatus(Request);
        g_Pump.ForwardSendOk = 0;
        InterlockedIncrement(&g_Pump.FwdFailCount);
        g_Pump.FwdLastStatus = status;
        WdfRequestComplete(Request, status);
    } else {
        g_Pump.ForwardSendOk = 1;
        InterlockedIncrement(&g_Pump.FwdCount);
    }
}

// ---------------------------------------------------------------------------------------
// Control device (user-mode side)
// ---------------------------------------------------------------------------------------
VOID
PumpEvtControlIoRead(
    _In_ WDFQUEUE Queue,
    _In_ WDFREQUEST Request,
    _In_ size_t Length
    )
{
    NTSTATUS status;

    UNREFERENCED_PARAMETER(Queue);
    UNREFERENCED_PARAMETER(Length);

    InterlockedIncrement(&g_Pump.CntRead);
    if (g_Pump.RawReadQueue == NULL) {
        g_Pump.ReadFwdStatus = STATUS_DEVICE_NOT_READY;
        WdfRequestComplete(Request, STATUS_DEVICE_NOT_READY);
        return;
    }
    status = WdfRequestForwardToIoQueue(Request, g_Pump.RawReadQueue);
    g_Pump.ReadFwdStatus = status;
    if (!NT_SUCCESS(status)) {
        WdfRequestComplete(Request, status);
    }
}

VOID
PumpEvtControlIoDeviceControl(
    _In_ WDFQUEUE Queue,
    _In_ WDFREQUEST Request,
    _In_ size_t OutputBufferLength,
    _In_ size_t InputBufferLength,
    _In_ ULONG IoControlCode
    )
{
    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
    size_t bytesReturned = 0;

    UNREFERENCED_PARAMETER(Queue);
    UNREFERENCED_PARAMETER(InputBufferLength);

    if (IoControlCode == IOCTL_MACTOUCH_READ_FRAME) {
        if (OutputBufferLength < 8) {
            WdfRequestComplete(Request, STATUS_BUFFER_TOO_SMALL);
            return;
        }
        InterlockedIncrement(&g_Pump.CntRead);
        if (g_Pump.RawReadQueue == NULL) {
            g_Pump.ReadFwdStatus = STATUS_DEVICE_NOT_READY;
            WdfRequestComplete(Request, STATUS_DEVICE_NOT_READY);
            return;
        }
        status = WdfRequestForwardToIoQueue(Request, g_Pump.RawReadQueue);
        g_Pump.ReadFwdStatus = status;
        if (!NT_SUCCESS(status)) {
            WdfRequestComplete(Request, status);
        }
        return;
    }
    if (IoControlCode == IOCTL_MACTOUCH_GET_STATE) {
        PMACTOUCH_DIAG out = NULL;
        if (OutputBufferLength < sizeof(MACTOUCH_DIAG)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            status = WdfRequestRetrieveOutputBuffer(Request, sizeof(MACTOUCH_DIAG), (PVOID *)&out, NULL);
            if (NT_SUCCESS(status)) {
                ULONG i;
                RtlZeroMemory(out, sizeof(MACTOUCH_DIAG));
                out->ModeSwitched = g_Pump.ModeSwitched;
                out->ConfigureAttempts = g_Pump.ConfigureAttempts;
                out->LastModeSwitchStatus = g_Pump.LastModeSwitchStatus;
                out->CntInternal = g_Pump.CntInternal;
                out->CntDelivered = g_Pump.CntDelivered;
                out->CntDropped = g_Pump.CntDropped;
                out->CntDefault = g_Pump.CntDefault;
                out->CntDeviceControl = g_Pump.CntDeviceControl;
                out->IoctlCount = g_Pump.IoctlCount;
                for (i = 0; i < 16; i++) {
                    out->IoctlLog[i] = g_Pump.IoctlLog[i];
                }
                out->DetourResult = g_Pump.DetourResult;
                out->FwdCount = g_Pump.FwdCount;
                out->FwdFailCount = g_Pump.FwdFailCount;
                out->FwdLastStatus = g_Pump.FwdLastStatus;
                out->TransportSent = g_Pump.TransportSent;
                out->TransportDone = g_Pump.TransportDone;
                out->TransportFailed = g_Pump.TransportFailed;
                out->TransportNonTouch = g_Pump.TransportNonTouch;
                out->TransportOutstanding = g_Pump.TransportOutstanding;
                out->ClientIdFirst4 = g_Pump.ClientIdFirst4;
                out->OldDispatchLow = (LONG)(g_Pump.OldDispatch & 0xFFFFFFFF);
                out->NewDispatchLow = (LONG)(g_Pump.NewDispatch & 0xFFFFFFFF);
                out->ForwardSendOk = g_Pump.ForwardSendOk;
                out->TransportLastStatus = g_Pump.TransportLastStatus;
                out->CntRead = g_Pump.CntRead;
                out->ReadFwdStatus = g_Pump.ReadFwdStatus;
                bytesReturned = sizeof(MACTOUCH_DIAG);
            }
        }
    }

    WdfRequestCompleteWithInformation(Request, status, bytesReturned);
}

// ---------------------------------------------------------------------------------------
// Timers / workers / power
// ---------------------------------------------------------------------------------------
VOID
PumpEvtRetryTimer(
    _In_ WDFTIMER Timer
    )
{
    UNREFERENCED_PARAMETER(Timer);

    if (InterlockedCompareExchange(&g_Pump.Configured, 0, 0) == 0) {
        return;
    }
    PumpTryConfigure();
    PumpEnsureRead();
    PumpDumpCounters();
    WdfTimerStart(g_Pump.RetryTimer, WDF_REL_TIMEOUT_IN_SEC(MODE_SWITCH_RETRY_SEC));
}

VOID
PumpEvtReadWorker(
    _In_ WDFWORKITEM WorkItem
    )
{
    UNREFERENCED_PARAMETER(WorkItem);
    PumpEnsureRead();
}

NTSTATUS
PumpEvtSelfManagedIoInit(
    _In_ WDFDEVICE Device
    )
{
    g_Pump.FilterDevice = Device;
    g_Pump.WdmDeviceObject = WdfDeviceWdmGetDeviceObject(Device);
    g_Pump.LowerTarget = WdfDeviceGetIoTarget(Device);
    PumpDebug(10, g_Pump.LowerTarget != NULL ? 1 : 0);

    if (g_Pump.DetourDone == 0) {
        g_Pump.DetourResult = PumpDetour();
        InterlockedExchange(&g_Pump.DetourDone, 1);
    }
    PumpDebug(11, g_Pump.DetourResult);
    PumpDebug(12, g_Pump.ClientIdFirst4);
    PumpDebug(13, (LONG)(g_Pump.OldDispatch & 0xFFFFFFFF));
    PumpDebug(14, (LONG)(g_Pump.NewDispatch & 0xFFFFFFFF));

    InterlockedExchange(&g_Pump.Configured, 1);
    InterlockedExchange(&g_Pump.ModeSwitched, 0);
    PumpTryConfigure();
    PumpDumpCounters();
    PumpEnsureRead();
    WdfTimerStart(g_Pump.RetryTimer, WDF_REL_TIMEOUT_IN_SEC(MODE_SWITCH_RETRY_SEC));
    return STATUS_SUCCESS;
}

NTSTATUS
PumpEvtSelfManagedIoRestart(
    _In_ WDFDEVICE Device
    )
{
    g_Pump.LowerTarget = WdfDeviceGetIoTarget(Device);
    InterlockedExchange(&g_Pump.Configured, 1);
    InterlockedExchange(&g_Pump.ModeSwitched, 0);
    PumpTryConfigure();
    PumpEnsureRead();
    WdfTimerStart(g_Pump.RetryTimer, WDF_REL_TIMEOUT_IN_SEC(MODE_SWITCH_RETRY_SEC));
    return STATUS_SUCCESS;
}

VOID
PumpEvtSelfManagedIoCleanup(
    _In_ WDFDEVICE Device
    )
{
    WDFREQUEST request = NULL;

    UNREFERENCED_PARAMETER(Device);

    InterlockedExchange(&g_Pump.Configured, 0);
    if (g_Pump.RetryTimer != NULL) {
        WdfTimerStop(g_Pump.RetryTimer, TRUE);
    }
    while (g_Pump.RawReadQueue != NULL &&
           NT_SUCCESS(WdfIoQueueRetrieveNextRequest(g_Pump.RawReadQueue, &request))) {
        WdfRequestComplete(request, STATUS_CANCELLED);
    }
}

NTSTATUS
PumpEvtD0Exit(
    _In_ WDFDEVICE Device,
    _In_ WDF_POWER_DEVICE_STATE TargetState
    )
{
    UNREFERENCED_PARAMETER(Device);
    UNREFERENCED_PARAMETER(TargetState);
    InterlockedExchange(&g_Pump.Configured, 0);
    return STATUS_SUCCESS;
}

// ---------------------------------------------------------------------------------------
// Device / driver setup
// ---------------------------------------------------------------------------------------
static NTSTATUS
PumpCreateControlDevice(
    _In_ WDFDRIVER Driver
    )
{
    NTSTATUS status;
    PWDFDEVICE_INIT deviceInit;
    WDFDEVICE controlDevice;
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_IO_QUEUE_CONFIG queueConfig;
    WDF_TIMER_CONFIG timerConfig;
    WDF_WORKITEM_CONFIG workItemConfig;
    UNICODE_STRING deviceName;
    UNICODE_STRING symLink;
    UNICODE_STRING sddl;

    RtlInitUnicodeString(&deviceName, L"\\Device\\mactouchpump2");
    RtlInitUnicodeString(&symLink, L"\\DosDevices\\mactouchpump2");
    RtlInitUnicodeString(&sddl, L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)");

    deviceInit = WdfControlDeviceInitAllocate(Driver, &sddl);
    if (deviceInit == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    WdfDeviceInitSetDeviceType(deviceInit, FILE_DEVICE_UNKNOWN);
    WdfDeviceInitSetExclusive(deviceInit, FALSE);
    status = WdfDeviceInitAssignName(deviceInit, &deviceName);
    if (!NT_SUCCESS(status)) {
        WdfDeviceInitFree(deviceInit);
        return status;
    }

    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    status = WdfDeviceCreate(&deviceInit, &attributes, &controlDevice);
    if (!NT_SUCCESS(status)) {
        WdfDeviceInitFree(deviceInit);
        return status;
    }
    g_Pump.ControlDevice = controlDevice;

    status = WdfDeviceCreateSymbolicLink(controlDevice, &symLink);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_IO_QUEUE_CONFIG_INIT(&queueConfig, WdfIoQueueDispatchManual);
    queueConfig.PowerManaged = WdfFalse;
    status = WdfIoQueueCreate(controlDevice, &queueConfig, WDF_NO_OBJECT_ATTRIBUTES, &g_Pump.RawReadQueue);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_IO_QUEUE_CONFIG_INIT_DEFAULT_QUEUE(&queueConfig, WdfIoQueueDispatchParallel);
    queueConfig.PowerManaged = WdfFalse;
    queueConfig.EvtIoRead = PumpEvtControlIoRead;
    queueConfig.EvtIoDeviceControl = PumpEvtControlIoDeviceControl;
    status = WdfIoQueueCreate(controlDevice, &queueConfig, WDF_NO_OBJECT_ATTRIBUTES, NULL);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_TIMER_CONFIG_INIT(&timerConfig, PumpEvtRetryTimer);
    timerConfig.AutomaticSerialization = TRUE;
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = controlDevice;
    attributes.ExecutionLevel = WdfExecutionLevelPassive;
    status = WdfTimerCreate(&timerConfig, &attributes, &g_Pump.RetryTimer);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_WORKITEM_CONFIG_INIT(&workItemConfig, PumpEvtReadWorker);
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = controlDevice;
    status = WdfWorkItemCreate(&workItemConfig, &attributes, &g_Pump.ReadWorker);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WdfControlFinishInitializing(controlDevice);
    return STATUS_SUCCESS;
}

NTSTATUS
PumpEvtDeviceAdd(
    _In_ WDFDRIVER Driver,
    _Inout_ PWDFDEVICE_INIT DeviceInit
    )
{
    NTSTATUS status;
    WDF_PNPPOWER_EVENT_CALLBACKS pnpPowerCallbacks;
    WDF_OBJECT_ATTRIBUTES objectAttributes;
    WDFDEVICE device;
    WDF_IO_QUEUE_CONFIG queueConfig;

    UNREFERENCED_PARAMETER(Driver);

    WdfFdoInitSetFilter(DeviceInit);

    WDF_PNPPOWER_EVENT_CALLBACKS_INIT(&pnpPowerCallbacks);
    pnpPowerCallbacks.EvtDeviceSelfManagedIoInit = PumpEvtSelfManagedIoInit;
    pnpPowerCallbacks.EvtDeviceSelfManagedIoRestart = PumpEvtSelfManagedIoRestart;
    pnpPowerCallbacks.EvtDeviceSelfManagedIoCleanup = PumpEvtSelfManagedIoCleanup;
    pnpPowerCallbacks.EvtDeviceD0Exit = PumpEvtD0Exit;
    WdfDeviceInitSetPnpPowerEventCallbacks(DeviceInit, &pnpPowerCallbacks);

    WDF_OBJECT_ATTRIBUTES_INIT(&objectAttributes);
    status = WdfDeviceCreate(&DeviceInit, &objectAttributes, &device);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    g_Pump.FilterDevice = device;
    g_Pump.WdmDeviceObject = WdfDeviceWdmGetDeviceObject(device);
    g_Pump.LowerTarget = WdfDeviceGetIoTarget(device);
    PumpDebug(9, g_Pump.LowerTarget != NULL ? 1 : 0);

    WDF_IO_QUEUE_CONFIG_INIT_DEFAULT_QUEUE(&queueConfig, WdfIoQueueDispatchParallel);
    queueConfig.PowerManaged = WdfFalse;
    queueConfig.EvtIoInternalDeviceControl = PumpEvtInternalDeviceControl;
    queueConfig.EvtIoDeviceControl = PumpEvtIoDeviceControl;
    queueConfig.EvtIoDefault = PumpEvtIoDefault;
    status = WdfIoQueueCreate(device, &queueConfig, WDF_NO_OBJECT_ATTRIBUTES, NULL);
    PumpDebug(8, status);
    return status;
}

VOID
PumpEvtDriverCleanup(
    _In_ WDFOBJECT DriverObject
    )
{
    UNREFERENCED_PARAMETER(DriverObject);
    if (g_Pump.ControlDevice != NULL) {
        WdfObjectDelete(g_Pump.ControlDevice);
        g_Pump.ControlDevice = NULL;
    }
    g_Pump.RawReadQueue = NULL;
    g_Pump.RetryTimer = NULL;
    g_Pump.ReadWorker = NULL;
}

NTSTATUS
DriverEntry(
    _In_ PDRIVER_OBJECT DriverObject,
    _In_ PUNICODE_STRING RegistryPath
    )
{
    NTSTATUS status;
    WDF_DRIVER_CONFIG config;
    WDF_OBJECT_ATTRIBUTES driverAttributes;
    WDFDRIVER driver;

    RtlZeroMemory(&g_Pump, sizeof(g_Pump));
    g_Pump.DetourResult = -1;

    WDF_DRIVER_CONFIG_INIT(&config, PumpEvtDeviceAdd);
    WDF_OBJECT_ATTRIBUTES_INIT(&driverAttributes);
    driverAttributes.EvtCleanupCallback = PumpEvtDriverCleanup;
    status = WdfDriverCreate(DriverObject, RegistryPath, &driverAttributes, &config, &driver);
    PumpDebug(0, status);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    status = PumpCreateControlDevice(driver);
    PumpDebug(1, status);
    return status;
}
