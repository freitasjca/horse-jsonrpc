program HorseJsonRpcTests;

{$APPTYPE CONSOLE}
{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}
{$M+}

// Mirror Horse.JsonRpc.Rtti's auto-gate so the test skips the RTTI section
// on FPC 3.2.2 at compile time. `{$DEFINE}` has unit-local scope, so this
// must be repeated here — it's not inherited from the unit's gate.
{$IF DEFINED(FPC) AND (FPC_FULLVERSION < 30301)}
  {$DEFINE JSONRPC_NO_RTTI}
{$IFEND}

{
  horse-jsonrpc — JSON-RPC 2.0 conformance test (in-process, no transport)
  =======================================================================
  Destination: horse-jsonrpc/tests/HorseJsonRpcTests.dpr

  Drives THorseJsonRpcServer.Dispatch directly with the request/response
  pairs from the JSON-RPC 2.0 specification, section 7 ("Examples"), plus
  the envelope, config and RTTI cases that section does not cover. No socket
  is opened, so the same program is the gate on Delphi and on FPC and does
  not depend on which Horse provider is compiled in. The HTTP binding is
  exercised separately by samples/HorseJsonRpcSample.dpr + tests/spec-examples.sh.

  Comparison is structural: member order is ignored, batch responses are
  matched as a multiset (the spec leaves their order open), and an "error"
  object in the actual output may carry a "data" member the expected form
  omits (the server adds a human-readable detail there). Nothing else may
  differ.

  Exit code 0 = every check passed; 1 otherwise. Prints one line per check.
}

uses
{$IF DEFINED(FPC)}
  {$IF DEFINED(UNIX)}cthreads,{$ENDIF}
  SysUtils,
  Classes,
  Math,
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.Math,
{$ENDIF}
  Horse.JsonRpc.Json,
  Horse.JsonRpc,
  Horse.JsonRpc.Rtti;

{$IF DEFINED(FPC)}
  {$RTTI EXPLICIT METHODS([vcPublic])}
{$ENDIF}

type
  ICalculator = interface(IInvokable)
    ['{3B0C7B1E-5A5E-4C4C-9B0D-6F1F0E2D7A11}']
    function Add(const A, B: Integer): Integer;
    function Greet(const AName: string): string;
    function IsPositive(const AValue: Integer): Boolean;
    function Half(const AValue: Double): Double;
    function Echo(const AObject: TJsonObjectNode): TJsonObjectNode;
    procedure Ping;
  end;

  // Plain TInterfacedObject, reference counting left ON. The server's RTTI
  // wrapper holds an interface reference for as long as the server lives, so
  // TRttiMethod.Invoke's own AddRef/Release pair can never reach zero.
  // Do NOT override _AddRef/_Release to return -1 here: the gRPC work found
  // that an interface whose class does so access-violates on FPC trunk when
  // it enters a generic method (RegisterService<T> is one).
  TCalculator = class(TInterfacedObject, ICalculator)
  public
    function Add(const A, B: Integer): Integer;
    function Greet(const AName: string): string;
    function IsPositive(const AValue: Integer): Boolean;
    function Half(const AValue: Double): Double;
    function Echo(const AObject: TJsonObjectNode): TJsonObjectNode;
    procedure Ping;
  end;

var
  GPassed: Integer = 0;
  GFailed: Integer = 0;
  GNotifications: Integer = 0;
  GPings: Integer = 0;
  GServer: THorseJsonRpcServer;
  GCalculator: ICalculator;

{ TCalculator }

function TCalculator.Add(const A, B: Integer): Integer;
begin
  Result := A + B;
end;

function TCalculator.Greet(const AName: string): string;
begin
  Result := 'Hello, ' + AName;
end;

function TCalculator.IsPositive(const AValue: Integer): Boolean;
begin
  Result := AValue > 0;
end;

function TCalculator.Half(const AValue: Double): Double;
begin
  Result := AValue / 2;
end;

function TCalculator.Echo(const AObject: TJsonObjectNode): TJsonObjectNode;
begin
  // The parameter is NON-owning; the return value is owned by the dispatcher.
  Result := TJsonObjectNode(JsonClone(AObject));
end;

procedure TCalculator.Ping;
begin
  Inc(GPings);
end;

{ Procedural handlers (plain functions: the one shape every compiler binds) }

function H_Subtract(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LArr: TJsonArrayNode;
  LObj: TJsonObjectNode;
  A, B: Int64;
begin
  LArr := ACall.ParamsAsArray;
  if LArr <> nil then
  begin
    A := JsonAsInt64(JsonArrayItem(LArr, 0));
    B := JsonAsInt64(JsonArrayItem(LArr, 1));
  end
  else
  begin
    LObj := ACall.ParamsAsObject;
    A := JsonAsInt64(JsonObjectFind(LObj, 'minuend'));
    B := JsonAsInt64(JsonObjectFind(LObj, 'subtrahend'));
  end;
  Result := JsonNewInt64(A - B);
end;

function H_Sum(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LArr: TJsonArrayNode;
  I: Integer;
  LSum: Int64;
begin
  LSum := 0;
  LArr := ACall.ParamsAsArray;
  if LArr <> nil then
    for I := 0 to JsonArrayCount(LArr) - 1 do
      LSum := LSum + JsonAsInt64(JsonArrayItem(LArr, I));
  Result := JsonNewInt64(LSum);
end;

function H_Notify(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  Inc(GNotifications);
  Result := nil;
end;

function H_GetData(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LArr: TJsonArrayNode;
begin
  LArr := JsonNewArray;
  JsonArrayAdd(LArr, JsonNewString('hello'));
  JsonArrayAdd(LArr, JsonNewInt64(5));
  Result := LArr;
end;

function H_RaiseCustom(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LData: TJsonObjectNode;
begin
  LData := JsonNewObject;
  JsonObjectAdd(LData, 'x', JsonNewInt64(1));
  raise EHorseJsonRpcError.Create(-32001, 'Custom failure', LData);
end;

function H_RaiseInternal(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  raise Exception.Create('boom');
end;

function H_Null(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  Result := nil;
end;

function H_EchoId(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  // Returns the id it was called with, so string and null ids can be checked.
  if ACall.Id = nil then
    Result := JsonNewString('notification')
  else
    Result := JsonClone(ACall.Id);
end;

{ Structural comparison }

function JsonMatches(const AExpected, AActual: TJsonNode): Boolean; forward;

function ArrayMatchesAsMultiset(const AExpected, AActual: TJsonArrayNode): Boolean;
var
  LUsed: array of Boolean;
  I, J: Integer;
  LFound: Boolean;
begin
  Result := False;
  if JsonArrayCount(AExpected) <> JsonArrayCount(AActual) then
    Exit;
  SetLength(LUsed, JsonArrayCount(AActual));
  for I := 0 to JsonArrayCount(AExpected) - 1 do
  begin
    LFound := False;
    for J := 0 to JsonArrayCount(AActual) - 1 do
      if (not LUsed[J]) and JsonMatches(JsonArrayItem(AExpected, I), JsonArrayItem(AActual, J)) then
      begin
        LUsed[J] := True;
        LFound := True;
        Break;
      end;
    if not LFound then
      Exit;
  end;
  Result := True;
end;

function ObjectMatches(const AExpected, AActual: TJsonObjectNode): Boolean;
var
  I: Integer;
  LName: string;
  LActualValue: TJsonNode;
begin
  Result := False;
  // every expected member present and matching
  for I := 0 to JsonObjectCount(AExpected) - 1 do
  begin
    LName := JsonObjectName(AExpected, I);
    LActualValue := JsonObjectFind(AActual, LName);
    if (LActualValue = nil) or not JsonMatches(JsonObjectValue(AExpected, I), LActualValue) then
      Exit;
  end;
  // no unexpected member, except an error detail the spec example omits
  for I := 0 to JsonObjectCount(AActual) - 1 do
  begin
    LName := JsonObjectName(AActual, I);
    if (LName <> 'data') and (JsonObjectFind(AExpected, LName) = nil) then
      Exit;
  end;
  Result := True;
end;

function JsonMatches(const AExpected, AActual: TJsonNode): Boolean;
begin
  Result := False;
  if JsonKind(AExpected) <> JsonKind(AActual) then
    Exit;
  case JsonKind(AExpected) of
    jnkNull:    Result := True;
    jnkBoolean: Result := JsonAsBoolean(AExpected) = JsonAsBoolean(AActual);
    jnkNumber:
      if JsonIsIntegral(AExpected) and JsonIsIntegral(AActual) then
        Result := JsonAsInt64(AExpected) = JsonAsInt64(AActual)
      else
        Result := SameValue(JsonAsDouble(AExpected), JsonAsDouble(AActual), 1E-9);
    jnkString:  Result := JsonAsString(AExpected) = JsonAsString(AActual);
    jnkArray:   Result := ArrayMatchesAsMultiset(TJsonArrayNode(AExpected), TJsonArrayNode(AActual));
    jnkObject:  Result := ObjectMatches(TJsonObjectNode(AExpected), TJsonObjectNode(AActual));
  end;
end;

{ Harness }

procedure Check(const AName: string; const ACondition: Boolean; const ADetail: string = '');
begin
  if ACondition then
  begin
    Inc(GPassed);
    Writeln('PASS  ', AName);
  end
  else
  begin
    Inc(GFailed);
    Writeln('FAIL  ', AName);
    if ADetail <> '' then
      Writeln('      ', ADetail);
  end;
end;

/// Dispatches ARequest on AServer and compares with AExpected ('' = no response).
procedure Expect(const AServer: THorseJsonRpcServer; const AName, ARequest, AExpected: string);
var
  LHas: Boolean;
  LResponse: string;
  LExp, LAct: TJsonNode;
begin
  LHas := AServer.Dispatch(ARequest, LResponse);
  if AExpected = '' then
  begin
    Check(AName, (not LHas) and (LResponse = ''), 'expected no response, got: ' + LResponse);
    Exit;
  end;
  if not LHas then
  begin
    Check(AName, False, 'expected a response, got none');
    Exit;
  end;
  LExp := JsonParse(AExpected);
  LAct := JsonParse(LResponse);
  try
    if LExp = nil then
      Check(AName, False, 'test bug: expected text is not JSON: ' + AExpected)
    else if LAct = nil then
      Check(AName, False, 'response is not JSON: ' + LResponse)
    else
      Check(AName, JsonMatches(LExp, LAct), 'expected ' + AExpected + sLineBreak + '      actual   ' + LResponse);
  finally
    LExp.Free;
    LAct.Free;
  end;
end;

/// Dispatches and hands the parsed response back for ad-hoc assertions (caller frees).
function DispatchParsed(const AServer: THorseJsonRpcServer; const ARequest: string): TJsonNode;
var
  LResponse: string;
begin
  if AServer.Dispatch(ARequest, LResponse) then
    Result := JsonParse(LResponse)
  else
    Result := nil;
end;

procedure RegisterCommon(const AServer: THorseJsonRpcServer);
begin
  AServer.RegisterMethod('subtract', H_Subtract);
  AServer.RegisterMethod('sum', H_Sum);
  AServer.RegisterMethod('update', H_Notify);
  AServer.RegisterMethod('notify_hello', H_Notify);
  AServer.RegisterMethod('notify_sum', H_Notify);
  AServer.RegisterMethod('get_data', H_GetData);
  AServer.RegisterMethod('raise_custom', H_RaiseCustom);
  AServer.RegisterMethod('raise_internal', H_RaiseInternal);
  AServer.RegisterMethod('null_result', H_Null);
  AServer.RegisterMethod('echo_id', H_EchoId);
end;

{ ── Section 1: spec §7 examples, verbatim ─────────────────────────────── }

procedure TestSpecExamples;
begin
  Writeln('-- spec section 7 examples');
  Expect(GServer, '7.1 positional params',
    '{"jsonrpc": "2.0", "method": "subtract", "params": [42, 23], "id": 1}',
    '{"jsonrpc": "2.0", "result": 19, "id": 1}');
  Expect(GServer, '7.1 positional params, reversed',
    '{"jsonrpc": "2.0", "method": "subtract", "params": [23, 42], "id": 2}',
    '{"jsonrpc": "2.0", "result": -19, "id": 2}');
  Expect(GServer, '7.2 named params',
    '{"jsonrpc": "2.0", "method": "subtract", "params": {"subtrahend": 23, "minuend": 42}, "id": 3}',
    '{"jsonrpc": "2.0", "result": 19, "id": 3}');
  Expect(GServer, '7.2 named params, other order',
    '{"jsonrpc": "2.0", "method": "subtract", "params": {"minuend": 42, "subtrahend": 23}, "id": 4}',
    '{"jsonrpc": "2.0", "result": 19, "id": 4}');

  GNotifications := 0;
  Expect(GServer, '7.3 notification with params',
    '{"jsonrpc": "2.0", "method": "update", "params": [1,2,3,4,5]}', '');
  Check('7.3 notification was executed', GNotifications = 1);
  Expect(GServer, '7.3 notification, unknown method, still silent',
    '{"jsonrpc": "2.0", "method": "foobar"}', '');

  Expect(GServer, '7.4 non-existent method',
    '{"jsonrpc": "2.0", "method": "foobar", "id": "1"}',
    '{"jsonrpc": "2.0", "error": {"code": -32601, "message": "Method not found"}, "id": "1"}');
  Expect(GServer, '7.5 invalid JSON',
    '{"jsonrpc": "2.0", "method": "foobar, "params": "bar", "baz]',
    '{"jsonrpc": "2.0", "error": {"code": -32700, "message": "Parse error"}, "id": null}');
  Expect(GServer, '7.6 invalid Request object',
    '{"jsonrpc": "2.0", "method": 1, "params": "bar"}',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  Expect(GServer, '7.7 batch, invalid JSON',
    '[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},{"jsonrpc": "2.0", "method"]',
    '{"jsonrpc": "2.0", "error": {"code": -32700, "message": "Parse error"}, "id": null}');
  Expect(GServer, '7.8 empty array',
    '[]',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  Expect(GServer, '7.9 invalid batch (not empty)',
    '[1]',
    '[{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}]');
  Expect(GServer, '7.10 invalid batch',
    '[1,2,3]',
    '[{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null},' +
    ' {"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null},' +
    ' {"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}]');

  GNotifications := 0;
  Expect(GServer, '7.11 batch',
    '[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},' +
    ' {"jsonrpc": "2.0", "method": "notify_hello", "params": [7]},' +
    ' {"jsonrpc": "2.0", "method": "subtract", "params": [42,23], "id": "2"},' +
    ' {"foo": "boo"},' +
    ' {"jsonrpc": "2.0", "method": "foo.get", "params": {"name": "myself"}, "id": "5"},' +
    ' {"jsonrpc": "2.0", "method": "get_data", "id": "9"}]',
    '[{"jsonrpc": "2.0", "result": 7, "id": "1"},' +
    ' {"jsonrpc": "2.0", "result": 19, "id": "2"},' +
    ' {"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null},' +
    ' {"jsonrpc": "2.0", "error": {"code": -32601, "message": "Method not found"}, "id": "5"},' +
    ' {"jsonrpc": "2.0", "result": ["hello", 5], "id": "9"}]');
  Check('7.11 the notification inside the batch ran', GNotifications = 1);

  GNotifications := 0;
  Expect(GServer, '7.12 batch of notifications only',
    '[{"jsonrpc": "2.0", "method": "notify_sum", "params": [1,2,4]},' +
    ' {"jsonrpc": "2.0", "method": "notify_hello", "params": [7]}]', '');
  Check('7.12 both notifications ran', GNotifications = 2);
end;

{ ── Section 2: envelope rules beyond the examples ─────────────────────── }

procedure TestEnvelope;
var
  LNode, LError: TJsonNode;
begin
  Writeln('-- envelope');
  Expect(GServer, 'missing "jsonrpc" -> Invalid Request, id echoed',
    '{"method": "subtract", "params": [1, 1], "id": 11}',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": 11}');
  Expect(GServer, '"jsonrpc" of 1.0 -> Invalid Request',
    '{"jsonrpc": "1.0", "method": "subtract", "params": [1, 1], "id": 12}',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": 12}');
  Expect(GServer, '"id" of an invalid type -> Invalid Request, id null',
    '{"jsonrpc": "2.0", "method": "subtract", "params": [1, 1], "id": {"k": 1}}',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  Expect(GServer, '"params" as a string -> Invalid Request',
    '{"jsonrpc": "2.0", "method": "subtract", "params": "1,1", "id": 13}',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": 13}');
  Expect(GServer, 'scalar payload -> Invalid Request',
    '42',
    '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  Expect(GServer, 'empty payload -> Parse error',
    '',
    '{"jsonrpc": "2.0", "error": {"code": -32700, "message": "Parse error"}, "id": null}');
  Expect(GServer, 'null id is a request, echoed as null',
    '{"jsonrpc": "2.0", "method": "echo_id", "id": null}',
    '{"jsonrpc": "2.0", "result": "notification", "id": null}');
  Expect(GServer, 'string id echoed verbatim',
    '{"jsonrpc": "2.0", "method": "echo_id", "id": "abc-123"}',
    '{"jsonrpc": "2.0", "result": "abc-123", "id": "abc-123"}');
  Expect(GServer, 'nil result -> null',
    '{"jsonrpc": "2.0", "method": "null_result", "id": 14}',
    '{"jsonrpc": "2.0", "result": null, "id": 14}');
  Expect(GServer, 'method names fold case by default',
    '{"jsonrpc": "2.0", "method": "SUBTRACT", "params": [5, 3], "id": 15}',
    '{"jsonrpc": "2.0", "result": 2, "id": 15}');
  Expect(GServer, 'handler raises EHorseJsonRpcError -> code, message, data',
    '{"jsonrpc": "2.0", "method": "raise_custom", "id": 16}',
    '{"jsonrpc": "2.0", "error": {"code": -32001, "message": "Custom failure", "data": {"x": 1}}, "id": 16}');
  Expect(GServer, 'handler raises Exception -> Internal error',
    '{"jsonrpc": "2.0", "method": "raise_internal", "id": 17}',
    '{"jsonrpc": "2.0", "error": {"code": -32603, "message": "Internal error"}, "id": 17}');

  LNode := DispatchParsed(GServer, '{"jsonrpc": "2.0", "method": "raise_internal", "id": 18}');
  try
    LError := nil;
    if (LNode <> nil) and (JsonKind(LNode) = jnkObject) then
      LError := JsonObjectFind(TJsonObjectNode(LNode), 'error');
    Check('Internal error carries NO data by default (SEC: no message leak)',
      (LError <> nil) and (JsonKind(LError) = jnkObject) and (JsonObjectFind(TJsonObjectNode(LError), 'data') = nil));
  finally
    LNode.Free;
  end;

  Expect(GServer, 'notification whose handler raises is still silent',
    '{"jsonrpc": "2.0", "method": "raise_internal"}', '');
  Expect(GServer, 'batch mixing valid, unknown and notification',
    '[{"jsonrpc": "2.0", "method": "subtract", "params": [2, 1], "id": "a"},' +
    ' {"jsonrpc": "2.0", "method": "nope", "id": "b"},' +
    ' {"jsonrpc": "2.0", "method": "update"}]',
    '[{"jsonrpc": "2.0", "result": 1, "id": "a"},' +
    ' {"jsonrpc": "2.0", "error": {"code": -32601, "message": "Method not found"}, "id": "b"}]');
end;

{ ── Section 3: configuration ──────────────────────────────────────────── }

procedure TestConfig;
var
  LConfig: THorseJsonRpcConfig;
  LServer: THorseJsonRpcServer;
  LNode, LError, LData: TJsonNode;
begin
  Writeln('-- config');

  LConfig := THorseJsonRpcConfig.Default;
  LConfig.AllowNotifications := False;
  LServer := THorseJsonRpcServer.Create(LConfig);
  try
    RegisterCommon(LServer);
    Expect(LServer, 'AllowNotifications=False -> Invalid Request, id null',
      '{"jsonrpc": "2.0", "method": "update", "params": [1]}',
      '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  finally
    LServer.Free;
  end;

  LConfig := THorseJsonRpcConfig.Default;
  LConfig.AllowBatch := False;
  LServer := THorseJsonRpcServer.Create(LConfig);
  try
    RegisterCommon(LServer);
    Expect(LServer, 'AllowBatch=False -> one Invalid Request',
      '[{"jsonrpc": "2.0", "method": "subtract", "params": [2, 1], "id": 1}]',
      '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  finally
    LServer.Free;
  end;

  LConfig := THorseJsonRpcConfig.Default;
  LConfig.MaxBatchLength := 2;
  LServer := THorseJsonRpcServer.Create(LConfig);
  try
    RegisterCommon(LServer);
    Expect(LServer, 'MaxBatchLength=2, batch of 2 -> answered',
      '[{"jsonrpc": "2.0", "method": "subtract", "params": [2, 1], "id": 1},' +
      ' {"jsonrpc": "2.0", "method": "subtract", "params": [3, 1], "id": 2}]',
      '[{"jsonrpc": "2.0", "result": 1, "id": 1}, {"jsonrpc": "2.0", "result": 2, "id": 2}]');
    Expect(LServer, 'MaxBatchLength=2, batch of 3 -> one Invalid Request',
      '[{"jsonrpc": "2.0", "method": "subtract", "params": [2, 1], "id": 1},' +
      ' {"jsonrpc": "2.0", "method": "subtract", "params": [3, 1], "id": 2},' +
      ' {"jsonrpc": "2.0", "method": "subtract", "params": [4, 1], "id": 3}]',
      '{"jsonrpc": "2.0", "error": {"code": -32600, "message": "Invalid Request"}, "id": null}');
  finally
    LServer.Free;
  end;

  LConfig := THorseJsonRpcConfig.Default;
  LConfig.CaseSensitiveMethodNames := True;
  LServer := THorseJsonRpcServer.Create(LConfig);
  try
    RegisterCommon(LServer);
    Expect(LServer, 'CaseSensitiveMethodNames=True -> "SUBTRACT" not found',
      '{"jsonrpc": "2.0", "method": "SUBTRACT", "params": [5, 3], "id": 1}',
      '{"jsonrpc": "2.0", "error": {"code": -32601, "message": "Method not found"}, "id": 1}');
    Expect(LServer, 'CaseSensitiveMethodNames=True -> exact name found',
      '{"jsonrpc": "2.0", "method": "subtract", "params": [5, 3], "id": 2}',
      '{"jsonrpc": "2.0", "result": 2, "id": 2}');
  finally
    LServer.Free;
  end;

  LConfig := THorseJsonRpcConfig.Default;
  LConfig.ExposeInternalErrorMessages := True;
  LServer := THorseJsonRpcServer.Create(LConfig);
  try
    RegisterCommon(LServer);
    LNode := DispatchParsed(LServer, '{"jsonrpc": "2.0", "method": "raise_internal", "id": 1}');
    try
      LError := nil;
      LData := nil;
      if (LNode <> nil) and (JsonKind(LNode) = jnkObject) then
        LError := JsonObjectFind(TJsonObjectNode(LNode), 'error');
      if (LError <> nil) and (JsonKind(LError) = jnkObject) then
        LData := JsonObjectFind(TJsonObjectNode(LError), 'data');
      Check('ExposeInternalErrorMessages=True -> data holds class and message',
        (LData <> nil) and (JsonKind(LData) = jnkString) and (Pos('boom', JsonAsString(LData)) > 0),
        'data missing or without the exception message');
    finally
      LNode.Free;
    end;
  finally
    LServer.Free;
  end;

  // registry rules
  LServer := THorseJsonRpcServer.Create;
  try
    LServer.RegisterMethod('dup', H_Null);
    try
      LServer.RegisterMethod('DUP', H_Null);
      Check('duplicate name (case-folded) raises EHorseJsonRpcRegistry', False);
    except
      on E: EHorseJsonRpcRegistry do
        Check('duplicate name (case-folded) raises EHorseJsonRpcRegistry', True);
    end;
    try
      LServer.RegisterMethod('', H_Null);
      Check('empty name raises EHorseJsonRpcRegistry', False);
    except
      on E: EHorseJsonRpcRegistry do
        Check('empty name raises EHorseJsonRpcRegistry', True);
    end;
    Check('Count reflects registrations', LServer.Count = 1);
    Check('IsRegistered folds case', LServer.IsRegistered('Dup'));
  finally
    LServer.Free;
  end;
end;

{ ── Section 4: RTTI service registration ──────────────────────────────── }

procedure TestRtti;
begin
  Writeln('-- RTTI (Horse.JsonRpc.Rtti)');
  GCalculator := TCalculator.Create;
  THorseJsonRpcRtti.RegisterService<ICalculator>(GServer, GCalculator, 'calc.');
  Check('RegisterService registered six methods', GServer.IsRegistered('calc.Add') and GServer.IsRegistered('calc.Ping'));

  Expect(GServer, 'RTTI positional integers',
    '{"jsonrpc": "2.0", "method": "calc.add", "params": [2, 3], "id": 1}',
    '{"jsonrpc": "2.0", "result": 5, "id": 1}');
  Expect(GServer, 'RTTI named parameters, any order, case-insensitive names',
    '{"jsonrpc": "2.0", "method": "calc.Add", "params": {"b": 3, "A": 2}, "id": 2}',
    '{"jsonrpc": "2.0", "result": 5, "id": 2}');
  Expect(GServer, 'RTTI string in, string out',
    '{"jsonrpc": "2.0", "method": "calc.greet", "params": ["Horse"], "id": 3}',
    '{"jsonrpc": "2.0", "result": "Hello, Horse", "id": 3}');
  Expect(GServer, 'RTTI boolean out',
    '{"jsonrpc": "2.0", "method": "calc.ispositive", "params": [-1], "id": 4}',
    '{"jsonrpc": "2.0", "result": false, "id": 4}');
  Expect(GServer, 'RTTI double in and out',
    '{"jsonrpc": "2.0", "method": "calc.half", "params": [3], "id": 5}',
    '{"jsonrpc": "2.0", "result": 1.5, "id": 5}');
  Expect(GServer, 'RTTI JSON object parameter and return',
    '{"jsonrpc": "2.0", "method": "calc.echo", "params": [{"k": "v", "n": [1, 2]}], "id": 6}',
    '{"jsonrpc": "2.0", "result": {"k": "v", "n": [1, 2]}, "id": 6}');

  GPings := 0;
  Expect(GServer, 'RTTI procedure -> result null',
    '{"jsonrpc": "2.0", "method": "calc.ping", "id": 7}',
    '{"jsonrpc": "2.0", "result": null, "id": 7}');
  Check('RTTI procedure was invoked', GPings = 1);

  Expect(GServer, 'RTTI wrong positional count -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.add", "params": [1], "id": 8}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 8}');
  Expect(GServer, 'RTTI type mismatch -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.add", "params": ["1", 2], "id": 9}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 9}');
  Expect(GServer, 'RTTI fractional number for an Integer -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.add", "params": [1.5, 2], "id": 10}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 10}');
  Expect(GServer, 'RTTI missing named parameter -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.add", "params": {"a": 1}, "id": 11}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 11}');
  Expect(GServer, 'RTTI parameters omitted on a method that needs them -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.add", "id": 12}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 12}');
  Expect(GServer, 'RTTI wrong node class (array for TJSONObject) -> Invalid params',
    '{"jsonrpc": "2.0", "method": "calc.echo", "params": [[1, 2]], "id": 13}',
    '{"jsonrpc": "2.0", "error": {"code": -32602, "message": "Invalid params"}, "id": 13}');
end;

begin
  Writeln('horse-jsonrpc conformance  (', {$IF DEFINED(FPC)}'FPC'{$ELSE}'Delphi'{$ENDIF}, ')');
  ExitCode := 1;
  try
    GServer := THorseJsonRpcServer.Create;
    try
      RegisterCommon(GServer);
      TestSpecExamples;
      TestEnvelope;
      TestConfig;
{$IFDEF JSONRPC_NO_RTTI}
      // 3.2.2 cannot run the RTTI dispatch path; the unit auto-sets
      // JSONRPC_NO_RTTI when FPC_FULLVERSION < 30301. Announce the skip on
      // its own line so it is NOT silently counted as a pass (see
      // delphi-fpc-compat §20 and test-runbook rule "a skip is not a pass").
      Writeln('-- RTTI (Horse.JsonRpc.Rtti)');
      Writeln('SKIP  RTTI section — FPC 3.2.2 cannot dispatch TRttiMethod.Invoke on interfaces (needs FPC 3.3.1+ or Delphi)');
{$ELSE}
      TestRtti;
{$ENDIF}
    finally
      GServer.Free;
    end;
    Writeln;
    Writeln(GPassed, ' passed, ', GFailed, ' failed');
    if GFailed = 0 then
      ExitCode := 0;
  except
    on E: Exception do
    begin
      Writeln('ABORT ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
