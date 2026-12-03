program HorseJsonRpcSample;

{$APPTYPE CONSOLE}
{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}
{$M+}

(*
  horse-jsonrpc — HTTP sample server
  ==================================
  Destination: horse-jsonrpc/samples/HorseJsonRpcSample.dpr

  Mounts a JSON-RPC 2.0 endpoint at POST /rpc on port 9300 using whichever
  Horse provider the project defines select (none = Indy on Delphi,
  fphttpserver on FPC; HORSE_PROVIDER_CROSSSOCKET, HORSE_PROVIDER_NGHTTP2,
  ... as usual). The package itself never looks at those defines.

  Methods:
    subtract(a, b)   positional [a, b] or named {minuend, subtrahend}
    sum(...)         positional, any count
    update(...)      notification target (no result)
    get_data()       returns ["hello", 5]
    calc.Add / calc.Greet / calc.IsPositive / calc.Half / calc.Echo / calc.Ping
                     registered from ICalculator through Horse.JsonRpc.Rtti

  Drive it with tests/spec-examples.sh (curl + jq), or by hand:
    curl -s -X POST localhost:9300/rpc -H 'Content-Type: application/json' \
      -d '{"jsonrpc":"2.0","method":"subtract","params":[42,23],"id":1}'

  Written with plain procedures only so it also builds on FPC.
*)

uses
{$IF DEFINED(FPC)}
  {$IF DEFINED(UNIX)}cthreads,{$ENDIF}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  Horse,
  Horse.JsonRpc.Json,
  Horse.JsonRpc,
  Horse.JsonRpc.Rtti;

{$IF DEFINED(FPC)}
  {$RTTI EXPLICIT METHODS([vcPublic])}
{$ENDIF}

const
  PORT = 9300;

type
  ICalculator = interface(IInvokable)
    ['{9D5B2C0E-4B6A-4E1D-8E2A-0C3F6B7A1D22}']
    function Add(const A, B: Integer): Integer;
    function Greet(const AName: string): string;
    function IsPositive(const AValue: Integer): Boolean;
    function Half(const AValue: Double): Double;
    function Echo(const AObject: TJsonObjectNode): TJsonObjectNode;
    procedure Ping;
  end;

  // Reference counting left ON (no _AddRef/_Release override): the server's
  // RTTI wrapper holds a reference for its whole life, and overriding them
  // access-violates on FPC trunk inside generic methods. See README.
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
  GCalculator: ICalculator;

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
  Result := TJsonObjectNode(JsonClone(AObject));
end;

procedure TCalculator.Ping;
begin
end;

function H_Subtract(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LArr: TJsonArrayNode;
  LObj: TJsonObjectNode;
  LA, LB: TJsonNode;
begin
  LArr := ACall.ParamsAsArray;
  LObj := ACall.ParamsAsObject;
  if (LArr <> nil) and (JsonArrayCount(LArr) = 2) then
  begin
    LA := JsonArrayItem(LArr, 0);
    LB := JsonArrayItem(LArr, 1);
  end
  else if LObj <> nil then
  begin
    LA := JsonObjectFind(LObj, 'minuend');
    LB := JsonObjectFind(LObj, 'subtrahend');
  end
  else
  begin
    LA := nil;
    LB := nil;
  end;
  if (LA = nil) or (LB = nil) or (not JsonIsIntegral(LA)) or (not JsonIsIntegral(LB)) then
    raise EHorseJsonRpcError.Create(JSONRPC_INVALID_PARAMS, 'Invalid params',
      JsonNewString('subtract takes [minuend, subtrahend] or {"minuend","subtrahend"}, integers'));
  Result := JsonNewInt64(JsonAsInt64(LA) - JsonAsInt64(LB));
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
    begin
      if not JsonIsIntegral(JsonArrayItem(LArr, I)) then
        raise EHorseJsonRpcError.Create(JSONRPC_INVALID_PARAMS, 'Invalid params', JsonNewString('sum takes integers'));
      LSum := LSum + JsonAsInt64(JsonArrayItem(LArr, I));
    end;
  Result := JsonNewInt64(LSum);
end;

function H_Update(const ACall: THorseJsonRpcCall): TJsonNode;
begin
  Writeln('update called with ', ACall.ParamCount, ' parameter(s)');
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

procedure Ping(Req: THorseRequest; Res: THorseResponse);
begin
  Res.ContentType('text/plain').Send('pong');
end;

procedure Setup;
var
  LRpc: THorseJsonRpcServer;
begin
  // The process-wide default instance keeps this sample identical on Delphi
  // and FPC. With closures available, THorseJsonRpc.New(LOwnServer) mounts
  // any number of independent servers instead.
  LRpc := THorseJsonRpcServer.Default;
  LRpc.RegisterMethod('subtract', H_Subtract);
  LRpc.RegisterMethod('sum', H_Sum);
  LRpc.RegisterMethod('update', H_Update);
  LRpc.RegisterMethod('notify_hello', H_Update);
  LRpc.RegisterMethod('notify_sum', H_Update);
  LRpc.RegisterMethod('get_data', H_GetData);

{$IF NOT (DEFINED(FPC) AND (FPC_FULLVERSION < 30301))}
  GCalculator := TCalculator.Create;
  THorseJsonRpcRtti.RegisterService<ICalculator>(LRpc, GCalculator, 'calc.');
{$ENDIF}

  THorse.Get('/ping', Ping);
  THorse.Post('/rpc', THorseJsonRpc.New());
end;

begin
  try
    Setup;
    Writeln('horse-jsonrpc sample listening on http://localhost:', PORT, '/rpc  (', THorseJsonRpcServer.Default.Count, ' methods)');
    THorse.Listen(PORT);
  except
    on E: Exception do
    begin
      Writeln('ABORT ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
