unit Horse.JsonRpc;

{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}

// ============================================================================
//  Horse.JsonRpc
//  JSON-RPC 2.0 server (https://www.jsonrpc.org/specification) for the Horse
//  web framework, bound to HTTP POST. Provider-agnostic: it reads Req.Body and
//  writes Res.Send, so it runs unchanged on every Horse transport (Indy,
//  fphttpserver, HTTP.sys, epoll, IOCP, CrossSocket, mORMot, ICS, nghttp2).
//
//  Shape:
//    THorseJsonRpcServer  — the method registry + the dispatcher. One instance
//                           per logical server; register methods, then mount.
//    THorseJsonRpc.New    — the HTTP route handler that mounts a server:
//                             THorse.Post('/rpc', THorseJsonRpc.New(LServer));
//    Horse.JsonRpc.Rtti   — optional: register a whole IInvokable interface,
//                           parameters mapped from JSON by position or name.
//    Horse.JsonRpc.WebSocket — optional: the same dispatcher over a Horse
//                           WebSocket connection, one frame per request/batch.
//
//  Usage (Delphi):
//    LRpc := THorseJsonRpcServer.Create;
//    LRpc.RegisterMethod('subtract',
//      function(const ACall: THorseJsonRpcCall): TJsonNode
//      begin
//        Result := JsonNewInt64(JsonAsInt64(JsonArrayItem(ACall.ParamsAsArray, 0))
//                             - JsonAsInt64(JsonArrayItem(ACall.ParamsAsArray, 1)));
//      end);
//    THorse.Post('/rpc', THorseJsonRpc.New(LRpc));
//
//  Usage (FPC, or any compiler, through the process-wide default instance):
//    THorseJsonRpcServer.Default.RegisterMethod('subtract', SubtractProc);
//    THorse.Post('/rpc', THorseJsonRpc.New());
//
//  On FPC without FUNCTIONREFERENCES a THorseCallback can only be a plain
//  unit-scope procedure, so a per-instance closure cannot be returned there.
//  Horse.CORS and horse-request-guard accept the same limit and keep their
//  state in unit scope; this unit does the same ONLY for the default instance.
//  A second server on FPC is three lines: a plain procedure that calls
//  MySecondServer.Handle(Req, Res), mounted with THorse.Post.
//
//  Wire contract implemented (spec section numbers in brackets):
//    - "jsonrpc" must be exactly "2.0"; "method" a string; "params" an array
//      or an object when present; "id" a string, number or null [4, 4.1].
//    - A request without "id" is a notification: executed, never answered [4.1].
//    - Parse error -32700, Invalid Request -32600, Method not found -32601,
//      Invalid params -32602, Internal error -32603; -32000..-32099 are free
//      for application use through EHorseJsonRpcError [5.1].
//    - Batch: an array of calls; an empty array is ONE Invalid Request error;
//      every element is answered independently; a batch of only notifications
//      produces no body at all [6].
//    - A response carries either "result" or "error", never both, and echoes
//      the request's "id" (null when the id could not be read) [5].
//
//  HTTP binding: every JSON-RPC-level outcome is HTTP 200 with a JSON body;
//  only "nothing to answer" (notifications) changes the status, to
//  Config.NotificationHttpStatus (204 by default; MCP wants 202). Transport
//  refusals that happen before JSON is parsed are HTTP-level: 413 for an
//  oversized body, 415 when Config.RequireJsonContentType is on.
//
//  Threading: Dispatch is re-entrant and shares nothing per call. Register
//  methods before Listen; registration takes the same lock dispatch takes for
//  its lookup, so a late registration is safe but serialises briefly. The
//  handlers you register must be thread-safe themselves — providers call
//  them from arbitrary I/O or worker threads.
// ============================================================================

interface

uses
{$IF DEFINED(FPC)}
  SysUtils,
  Classes,
  SyncObjs,
  Generics.Collections,
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.Generics.Collections,
{$ENDIF}
  Horse.Request,
  Horse.Response,
  Horse.Callback,
  Horse.Proc,
  Horse.JsonRpc.Json;

const
  JSONRPC_VERSION          = '2.0';
  JSONRPC_PARSE_ERROR      = -32700;
  JSONRPC_INVALID_REQUEST  = -32600;
  JSONRPC_METHOD_NOT_FOUND = -32601;
  JSONRPC_INVALID_PARAMS   = -32602;
  JSONRPC_INTERNAL_ERROR   = -32603;
  /// Implementation-defined server errors: -32099 .. -32000 (spec 5.1).
  JSONRPC_SERVER_ERROR_MIN = -32099;
  JSONRPC_SERVER_ERROR_MAX = -32000;

type
  THorseJsonRpcConfig = record
    /// Upper bound on Req.Body length, in string characters (0 = unlimited).
    /// Exceeding it answers HTTP 413 before any JSON is parsed. Default 1 MB.
    MaxBodyLength: Int64;
    /// Upper bound on the number of calls in one batch (0 = unlimited).
    /// A longer batch is answered with ONE Invalid Request error. Default 32.
    MaxBatchLength: Integer;
    /// Accept batch (array) payloads. Default True. When False a batch is
    /// answered with one Invalid Request error.
    AllowBatch: Boolean;
    /// Execute notifications (requests without "id"). Default True. When
    /// False they are answered with an Invalid Request error carrying a null id.
    AllowNotifications: Boolean;
    /// Match "method" against registered names byte-for-byte. Default False:
    /// names are folded to lower case on registration and lookup, so an RTTI
    /// method "Add" answers "add", "Add" and "ADD" alike.
    CaseSensitiveMethodNames: Boolean;
    /// Put the exception class and message of an unexpected handler exception
    /// into error.data. Default False: the client sees only "Internal error".
    ExposeInternalErrorMessages: Boolean;
    /// Answer HTTP 415 unless Req.ContentType starts with "application/json"
    /// (which also admits application/json-rpc and application/jsonrequest).
    /// Default False: JSON-RPC is transport-agnostic and many clients omit it.
    RequireJsonContentType: Boolean;
    /// HTTP status when there is nothing to send back (a notification, or a
    /// batch made only of notifications). Default 204; MCP requires 202.
    NotificationHttpStatus: Integer;
    /// Content-Type of every JSON answer. Default 'application/json; charset=utf-8'.
    ContentType: string;

    class function Default: THorseJsonRpcConfig; static;
  end;

  /// Raise from a handler to answer with a specific JSON-RPC error object.
  /// Code is yours to choose; -32000..-32099 is the application range. AData,
  /// when given, becomes error.data and is owned by the exception until the
  /// dispatcher detaches it.
  EHorseJsonRpcError = class(Exception)
  private
    FCode: Integer;
    FData: TJsonNode;
  public
    constructor Create(const ACode: Integer; const AMessage: string; const AData: TJsonNode = nil); reintroduce;
    destructor Destroy; override;
    /// Hands error.data to the caller and forgets it.
    function DetachData: TJsonNode;
    property Code: Integer read FCode;
    property Data: TJsonNode read FData;
  end;

  /// Raised by RegisterMethod on a bad registration (empty or duplicate name).
  EHorseJsonRpcRegistry = class(Exception);

  /// One call as the dispatcher hands it to a handler. Every node is a
  /// NON-owning reference into the parsed request; do not free or keep any of
  /// them past the handler's return.
  THorseJsonRpcCall = class
  private
    FMethod: string;
    FParams: TJsonNode;
    FId: TJsonNode;
  public
    constructor Create(const AMethod: string; const AParams, AId: TJsonNode);
    /// The "method" member as sent (not case-folded).
    property Method: string read FMethod;
    /// The "params" member, or nil when absent.
    property Params: TJsonNode read FParams;
    /// The "id" member, or nil for a notification.
    property Id: TJsonNode read FId;
    function IsNotification: Boolean;
    /// Params when it is an array, else nil.
    function ParamsAsArray: TJsonArrayNode;
    /// Params when it is an object, else nil.
    function ParamsAsObject: TJsonObjectNode;
    function ParamCount: Integer;
  end;

  /// A procedural handler. Returns the "result" node (ownership passes to the
  /// dispatcher); nil means null. Raise EHorseJsonRpcError for a typed error;
  /// any other exception becomes Internal error (-32603).
  THorseJsonRpcHandler = {$IF DEFINED(FPC)}function{$ELSE}reference to function{$ENDIF}(const ACall: THorseJsonRpcCall): TJsonNode;

  /// Object form of a handler, for registrations that need state (the RTTI
  /// wrappers in Horse.JsonRpc.Rtti derive from this). The server owns it.
  THorseJsonRpcMethod = class
  public
    function Invoke(const ACall: THorseJsonRpcCall): TJsonNode; virtual; abstract;
  end;

  THorseJsonRpcServer = class
  private
    FConfig: THorseJsonRpcConfig;
    FMethods: TObjectDictionary<string, THorseJsonRpcMethod>;
    FLock: TCriticalSection;
    class var FDefault: THorseJsonRpcServer;
    function NormalizeName(const AName: string): string;
    function TryFind(const AName: string; out AMethod: THorseJsonRpcMethod): Boolean;
    function BuildResponse(const AId, AResult: TJsonNode): TJsonNode;
    function BuildError(const AId: TJsonNode; const ACode: Integer; const AMessage: string; const AData: TJsonNode): TJsonNode;
    /// Answers one request object. nil = nothing to send (notification).
    function ProcessOne(const ANode: TJsonNode): TJsonNode;
  public
    constructor Create; overload;
    constructor Create(const AConfig: THorseJsonRpcConfig); overload;
    destructor Destroy; override;

    /// Registers a procedural handler under AName. Raises EHorseJsonRpcRegistry
    /// when AName is empty or already registered.
    procedure RegisterMethod(const AName: string; const AHandler: THorseJsonRpcHandler); overload;
    /// Registers an object handler; the server takes ownership of AMethod
    /// (and frees it on failure too).
    procedure RegisterMethod(const AName: string; const AMethod: THorseJsonRpcMethod); overload;
    function IsRegistered(const AName: string): Boolean;
    function Count: Integer;

    /// The transport-neutral core: APayload in, AResponse out. Returns False
    /// when there is nothing to send (notification or notification-only
    /// batch); AResponse is then ''. Never raises for client input.
    function Dispatch(const APayload: string; out AResponse: string): Boolean;

    /// The HTTP POST binding. Reads AReq.Body, applies the transport-level
    /// checks, calls Dispatch, writes ARes.
    procedure Handle(const AReq: THorseRequest; const ARes: THorseResponse);

    property Config: THorseJsonRpcConfig read FConfig;

    /// Process-wide instance for programs that cannot capture state in a
    /// callback (FPC) or do not need more than one server. Created on first
    /// use with the default config; freed at unit finalization.
    class function Default: THorseJsonRpcServer; static;
  end;

  THorseJsonRpc = class
  public
{$IF NOT DEFINED(FPC)}
    /// Route handler bound to AServer:  THorse.Post('/rpc', THorseJsonRpc.New(LServer));
    class function New(const AServer: THorseJsonRpcServer): THorseCallback; overload;
{$ENDIF}
    /// Route handler bound to THorseJsonRpcServer.Default — every compiler.
    class function New: THorseCallback; overload;
  end;

/// Plain procedure form of THorseJsonRpc.New (the default instance), for
/// callers that prefer to mount it themselves. Three-argument shape on
/// purpose: that is the one signature THorseCallback accepts verbatim on
/// every compiler. ANext is not called (terminal handler).
procedure HorseJsonRpcHandle(AReq: THorseRequest; ARes: THorseResponse; ANext: TNextProc);

implementation

uses
{$IF DEFINED(FPC)}
  StrUtils;
{$ELSE}
  System.StrUtils;
{$ENDIF}

var
  GDefaultLock: TCriticalSection;

{ THorseJsonRpcConfig }

class function THorseJsonRpcConfig.Default: THorseJsonRpcConfig;
begin
  Result.MaxBodyLength               := 1024 * 1024;
  Result.MaxBatchLength              := 32;
  Result.AllowBatch                  := True;
  Result.AllowNotifications          := True;
  Result.CaseSensitiveMethodNames    := False;
  Result.ExposeInternalErrorMessages := False;
  Result.RequireJsonContentType      := False;
  Result.NotificationHttpStatus      := 204;
  Result.ContentType                 := 'application/json; charset=utf-8';
end;

{ EHorseJsonRpcError }

constructor EHorseJsonRpcError.Create(const ACode: Integer; const AMessage: string; const AData: TJsonNode);
begin
  inherited Create(AMessage);
  FCode := ACode;
  FData := AData;
end;

destructor EHorseJsonRpcError.Destroy;
begin
  FData.Free;
  inherited;
end;

function EHorseJsonRpcError.DetachData: TJsonNode;
begin
  Result := FData;
  FData := nil;
end;

{ THorseJsonRpcCall }

constructor THorseJsonRpcCall.Create(const AMethod: string; const AParams, AId: TJsonNode);
begin
  inherited Create;
  FMethod := AMethod;
  FParams := AParams;
  FId := AId;
end;

function THorseJsonRpcCall.IsNotification: Boolean;
begin
  Result := FId = nil;
end;

function THorseJsonRpcCall.ParamsAsArray: TJsonArrayNode;
begin
  if (FParams <> nil) and (JsonKind(FParams) = jnkArray) then
    Result := TJsonArrayNode(FParams)
  else
    Result := nil;
end;

function THorseJsonRpcCall.ParamsAsObject: TJsonObjectNode;
begin
  if (FParams <> nil) and (JsonKind(FParams) = jnkObject) then
    Result := TJsonObjectNode(FParams)
  else
    Result := nil;
end;

function THorseJsonRpcCall.ParamCount: Integer;
begin
  if FParams = nil then
    Result := 0
  else
    case JsonKind(FParams) of
      jnkArray:  Result := JsonArrayCount(TJsonArrayNode(FParams));
      jnkObject: Result := JsonObjectCount(TJsonObjectNode(FParams));
    else
      Result := 0;
    end;
end;

{ TProcMethod — adapts a procedural handler to the object form }

type
  TProcMethod = class(THorseJsonRpcMethod)
  private
    FHandler: THorseJsonRpcHandler;
  public
    constructor Create(const AHandler: THorseJsonRpcHandler);
    function Invoke(const ACall: THorseJsonRpcCall): TJsonNode; override;
  end;

constructor TProcMethod.Create(const AHandler: THorseJsonRpcHandler);
begin
  inherited Create;
  FHandler := AHandler;
end;

function TProcMethod.Invoke(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  Result := FHandler(ACall);
end;

{ THorseJsonRpcServer }

constructor THorseJsonRpcServer.Create;
begin
  Create(THorseJsonRpcConfig.Default);
end;

constructor THorseJsonRpcServer.Create(const AConfig: THorseJsonRpcConfig);
begin
  inherited Create;
  FConfig := AConfig;
  FLock := TCriticalSection.Create;
  FMethods := TObjectDictionary<string, THorseJsonRpcMethod>.Create([doOwnsValues]);
end;

destructor THorseJsonRpcServer.Destroy;
begin
  FMethods.Free;
  FLock.Free;
  inherited;
end;

class function THorseJsonRpcServer.Default: THorseJsonRpcServer;
begin
  if FDefault = nil then
  begin
    GDefaultLock.Enter;
    try
      if FDefault = nil then
        FDefault := THorseJsonRpcServer.Create;
    finally
      GDefaultLock.Leave;
    end;
  end;
  Result := FDefault;
end;

function THorseJsonRpcServer.NormalizeName(const AName: string): string;
begin
  if FConfig.CaseSensitiveMethodNames then
    Result := AName
  else
    Result := LowerCase(AName);
end;

procedure THorseJsonRpcServer.RegisterMethod(const AName: string; const AHandler: THorseJsonRpcHandler);
begin
  if not Assigned(AHandler) then
    raise EHorseJsonRpcRegistry.CreateFmt('RegisterMethod(%s): handler is nil', [AName]);
  RegisterMethod(AName, TProcMethod.Create(AHandler));
end;

procedure THorseJsonRpcServer.RegisterMethod(const AName: string; const AMethod: THorseJsonRpcMethod);
var
  LKey: string;
begin
  try
    if AMethod = nil then
      raise EHorseJsonRpcRegistry.CreateFmt('RegisterMethod(%s): method object is nil', [AName]);
    if Trim(AName) = '' then
      raise EHorseJsonRpcRegistry.Create('RegisterMethod: method name is empty');
    LKey := NormalizeName(AName);
    FLock.Enter;
    try
      if FMethods.ContainsKey(LKey) then
        raise EHorseJsonRpcRegistry.CreateFmt('RegisterMethod(%s): already registered', [AName]);
      FMethods.Add(LKey, AMethod);
    finally
      FLock.Leave;
    end;
  except
    AMethod.Free;   // ownership was promised to the server; keep that promise on failure
    raise;
  end;
end;

function THorseJsonRpcServer.IsRegistered(const AName: string): Boolean;
var
  LMethod: THorseJsonRpcMethod;
begin
  Result := TryFind(AName, LMethod);
end;

function THorseJsonRpcServer.Count: Integer;
begin
  FLock.Enter;
  try
    Result := FMethods.Count;
  finally
    FLock.Leave;
  end;
end;

function THorseJsonRpcServer.TryFind(const AName: string; out AMethod: THorseJsonRpcMethod): Boolean;
begin
  FLock.Enter;
  try
    Result := FMethods.TryGetValue(NormalizeName(AName), AMethod);
  finally
    FLock.Leave;
  end;
end;

function THorseJsonRpcServer.BuildResponse(const AId, AResult: TJsonNode): TJsonNode;
var
  LObj: TJsonObjectNode;
begin
  LObj := JsonNewObject;
  try
    JsonObjectAdd(LObj, 'jsonrpc', JsonNewString(JSONRPC_VERSION));
    if AResult = nil then
      JsonObjectAdd(LObj, 'result', JsonNewNull)
    else
      JsonObjectAdd(LObj, 'result', AResult);
    if AId = nil then
      JsonObjectAdd(LObj, 'id', JsonNewNull)
    else
      JsonObjectAdd(LObj, 'id', JsonClone(AId));
  except
    LObj.Free;
    raise;
  end;
  Result := LObj;
end;

function THorseJsonRpcServer.BuildError(const AId: TJsonNode; const ACode: Integer; const AMessage: string; const AData: TJsonNode): TJsonNode;
var
  LObj, LErr: TJsonObjectNode;
begin
  LObj := JsonNewObject;
  try
    JsonObjectAdd(LObj, 'jsonrpc', JsonNewString(JSONRPC_VERSION));
    LErr := JsonNewObject;
    JsonObjectAdd(LObj, 'error', LErr);          // LObj owns LErr from here
    JsonObjectAdd(LErr, 'code', JsonNewInt64(ACode));
    JsonObjectAdd(LErr, 'message', JsonNewString(AMessage));
    if AData <> nil then
      JsonObjectAdd(LErr, 'data', AData);
    if AId = nil then
      JsonObjectAdd(LObj, 'id', JsonNewNull)
    else
      JsonObjectAdd(LObj, 'id', JsonClone(AId));
  except
    LObj.Free;
    raise;
  end;
  Result := LObj;
end;

function THorseJsonRpcServer.ProcessOne(const ANode: TJsonNode): TJsonNode;
var
  LObj: TJsonObjectNode;
  LVersion, LMethodNode, LParams, LId, LResult, LData: TJsonNode;
  LIsNotification: Boolean;
  LMethod: THorseJsonRpcMethod;
  LCall: THorseJsonRpcCall;
begin
  // ── envelope validation (spec 4) ───────────────────────────────────────
  if JsonKind(ANode) <> jnkObject then
  begin
    Result := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request', nil);
    Exit;
  end;
  LObj := TJsonObjectNode(ANode);

  // "id": string, number or null when present; absent means notification.
  // Read it first so later errors can echo it (spec 5: id is null only when
  // it could not be read at all).
  LId := JsonObjectFind(LObj, 'id');
  LIsNotification := LId = nil;
  if (LId <> nil) and not (JsonKind(LId) in [jnkString, jnkNumber, jnkNull]) then
  begin
    Result := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('"id" must be a string, a number or null'));
    Exit;
  end;

  LVersion := JsonObjectFind(LObj, 'jsonrpc');
  if (LVersion = nil) or (JsonKind(LVersion) <> jnkString) or (JsonAsString(LVersion) <> JSONRPC_VERSION) then
  begin
    Result := BuildError(LId, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('"jsonrpc" must be "2.0"'));
    Exit;
  end;

  LMethodNode := JsonObjectFind(LObj, 'method');
  if (LMethodNode = nil) or (JsonKind(LMethodNode) <> jnkString) then
  begin
    Result := BuildError(LId, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('"method" must be a string'));
    Exit;
  end;

  LParams := JsonObjectFind(LObj, 'params');
  if (LParams <> nil) and not (JsonKind(LParams) in [jnkArray, jnkObject]) then
  begin
    Result := BuildError(LId, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('"params" must be an array or an object'));
    Exit;
  end;

  if LIsNotification and not FConfig.AllowNotifications then
  begin
    Result := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('notifications are disabled on this server'));
    Exit;
  end;

  // ── lookup ─────────────────────────────────────────────────────────────
  if not TryFind(JsonAsString(LMethodNode), LMethod) then
  begin
    if LIsNotification then
      Result := nil
    else
      Result := BuildError(LId, JSONRPC_METHOD_NOT_FOUND, 'Method not found', nil);
    Exit;
  end;

  // ── invoke ─────────────────────────────────────────────────────────────
  Result := nil;
  // Handlers see Pascal nil for a JSON-null id so H_EchoId-style checks can
  // distinguish "no id / null id" from a string- or number-valued id with a
  // single `ACall.Id = nil` test. The response still echoes the original
  // LId (JSON-null node preserved) because BuildResponse reads LId directly.
  if (LId <> nil) and (JsonKind(LId) = jnkNull) then
    LCall := THorseJsonRpcCall.Create(JsonAsString(LMethodNode), LParams, nil)
  else
    LCall := THorseJsonRpcCall.Create(JsonAsString(LMethodNode), LParams, LId);
  try
    try
      LResult := LMethod.Invoke(LCall);
      if LIsNotification then
        LResult.Free                      // executed, never answered (spec 4.1)
      else
        Result := BuildResponse(LId, LResult);   // takes LResult
    except
      on E: EHorseJsonRpcError do
      begin
        if LIsNotification then
          Exit;
        Result := BuildError(LId, E.Code, E.Message, E.DetachData);
      end;
      on E: Exception do
      begin
        if LIsNotification then
          Exit;
        LData := nil;
        if FConfig.ExposeInternalErrorMessages then
          LData := JsonNewString(E.ClassName + ': ' + E.Message);
        Result := BuildError(LId, JSONRPC_INTERNAL_ERROR, 'Internal error', LData);
      end;
    end;
  finally
    LCall.Free;
  end;
end;

function THorseJsonRpcServer.Dispatch(const APayload: string; out AResponse: string): Boolean;
var
  LRoot, LOne: TJsonNode;
  LBatch: TJsonArrayNode;
  LOut: TJsonArrayNode;
  I, LCount: Integer;
begin
  AResponse := '';
  Result := False;

  LRoot := JsonParse(APayload);
  if LRoot = nil then
  begin
    LOne := BuildError(nil, JSONRPC_PARSE_ERROR, 'Parse error', nil);
    try
      AResponse := JsonToText(LOne);
    finally
      LOne.Free;
    end;
    Result := True;
    Exit;
  end;

  try
    if JsonKind(LRoot) = jnkArray then
    begin
      // ── batch (spec 6) ───────────────────────────────────────────────
      LBatch := TJsonArrayNode(LRoot);
      LCount := JsonArrayCount(LBatch);
      LOne := nil;
      if not FConfig.AllowBatch then
        LOne := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request', JsonNewString('batch requests are disabled on this server'))
      else if LCount = 0 then
        LOne := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request', nil)
      else if (FConfig.MaxBatchLength > 0) and (LCount > FConfig.MaxBatchLength) then
        LOne := BuildError(nil, JSONRPC_INVALID_REQUEST, 'Invalid Request',
          JsonNewString(Format('batch of %d calls exceeds the limit of %d', [LCount, FConfig.MaxBatchLength])));
      if LOne <> nil then
      begin
        try
          AResponse := JsonToText(LOne);
        finally
          LOne.Free;
        end;
        Result := True;
        Exit;
      end;

      LOut := JsonNewArray;
      try
        for I := 0 to LCount - 1 do
        begin
          LOne := ProcessOne(JsonArrayItem(LBatch, I));
          if LOne <> nil then
            JsonArrayAdd(LOut, LOne);
        end;
        if JsonArrayCount(LOut) > 0 then
        begin
          AResponse := JsonToText(LOut);
          Result := True;
        end;
      finally
        LOut.Free;
      end;
    end
    else
    begin
      // ── single call ──────────────────────────────────────────────────
      LOne := ProcessOne(LRoot);
      if LOne <> nil then
      begin
        try
          AResponse := JsonToText(LOne);
        finally
          LOne.Free;
        end;
        Result := True;
      end;
    end;
  finally
    LRoot.Free;
  end;
end;

procedure THorseJsonRpcServer.Handle(const AReq: THorseRequest; const ARes: THorseResponse);
var
  LBody, LResponse: string;
begin
  if FConfig.RequireJsonContentType and not StartsText('application/json', AReq.ContentType) then
  begin
    ARes.Status(415).ContentType('text/plain').Send('Unsupported Media Type: expected application/json');
    Exit;
  end;

  LBody := AReq.Body;
  if (FConfig.MaxBodyLength > 0) and (Length(LBody) > FConfig.MaxBodyLength) then
  begin
    ARes.Status(413).ContentType('text/plain').Send('Payload Too Large');
    Exit;
  end;

  if Dispatch(LBody, LResponse) then
    ARes.Status(200).ContentType(FConfig.ContentType).Send(LResponse)
  else
    ARes.Status(FConfig.NotificationHttpStatus).Send('');
end;

{ route handlers }

procedure HorseJsonRpcHandle(AReq: THorseRequest; ARes: THorseResponse; ANext: TNextProc);
begin
  THorseJsonRpcServer.Default.Handle(AReq, ARes);
end;

{ THorseJsonRpc }

{$IF NOT DEFINED(FPC)}
class function THorseJsonRpc.New(const AServer: THorseJsonRpcServer): THorseCallback;
begin
  if AServer = nil then
    raise EHorseJsonRpcRegistry.Create('THorseJsonRpc.New: server is nil');
  Result :=
    procedure(AReq: THorseRequest; ARes: THorseResponse; ANext: TNextProc)
    begin
      // Terminal route handler: like Horse's own two-argument callbacks, it
      // does not call ANext (see THorseCore.GetCallback).
      AServer.Handle(AReq, ARes);
    end;
end;
{$ENDIF}

class function THorseJsonRpc.New: THorseCallback;
begin
  // Plain unit-scope procedure, no '@': Delphi promotes it to the reference
  // type, FPC's THorseCallback record has an Implicit operator for the
  // three-argument THorseCallbackProc. Same note as horse-request-guard.
  Result := HorseJsonRpcHandle;
end;

initialization
  GDefaultLock := TCriticalSection.Create;

finalization
  THorseJsonRpcServer.FDefault.Free;
  THorseJsonRpcServer.FDefault := nil;
  GDefaultLock.Free;

end.
