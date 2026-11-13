unit Horse.JsonRpc.Rtti;

{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}

// Auto-gate: RTTI dispatch on interfaces requires FPC 3.3.1+ (see
// delphi-fpc-compat SKILL §20). On 3.2.2 the generic-holder pattern won't
// compile ("Global Generic template references static symtable") and the
// non-generic TValue.Make pattern used below raises EInvocationError at
// Invoke time for reasons local to 3.2.2's experimental Rtti / libffi
// binding — 59/59 green on FPC trunk 3.3.1, 7/14 RTTI tests fail on 3.2.2.
// Users on 3.2.2 can still register procedural handlers; only
// RegisterService<T> is unavailable, and it raises with a clear message.
{$IF DEFINED(FPC) AND (FPC_FULLVERSION < 30301)}
  {$DEFINE JSONRPC_NO_RTTI}
{$IFEND}

// ============================================================================
//  Horse.JsonRpc.Rtti
//  Registers every method of an IInvokable interface on a THorseJsonRpcServer
//  and maps JSON-RPC "params" onto the Pascal parameters, by position (array)
//  or by name (object, matched case-insensitively against the parameter
//  names). A separate unit so that programs using only procedural handlers
//  never pull in System.Rtti or, on FPC, libffi.
//
//  Usage:
//    type
//      ICalculator = interface(IInvokable)
//        ['{...}']
//        function Add(const A, B: Integer): Integer;
//        function Greet(const AName: string): string;
//        function Describe(const AParams: TJSONObject): TJSONObject;
//      end;
//    ...
//    THorseJsonRpcRtti.RegisterService<ICalculator>(LServer, TCalculator.Create);
//    // registers "Add", "Greet", "Describe" (case-folded unless the server's
//    // CaseSensitiveMethodNames is on); pass APrefix = 'calc.' for "calc.Add".
//
//  Supported parameter and return types (anything else is refused at
//  registration time, with the method and parameter named):
//    Integer family (tkInteger / tkInt64, FPC also tkQWord)   <- JSON number without fraction
//    Double, Single, Extended, Currency                        <- JSON number
//    Boolean                                                   <- JSON true/false
//    string                                                    <- JSON string
//    TJsonNode or a descendant (TJSONObject, TJSONArray, ...) <- that node, NON-owning
//    a procedure (no return)                                   -> result null
//    a TJsonNode return                                        -> taken over and freed by the dispatcher
//  var / out parameters are refused. A JSON null is not accepted for a scalar.
//
//  Rules carried over from the gRPC registry (Delphi-nghttp2, Nghttp2.Grpc.
//  Registry.pas), each one paid for on FPC:
//    - THorseJsonRpcInvokable is non-generic: it stores FIntf as IInvokable and
//      FIntfTypeInfo (= TypeInfo(T) at registration) separately; Invoke passes
//      TValue.Make(@FIntf, FIntfTypeInfo, ...) so FPC's type check in Invoke
//      sees "ICalculator", not "IUnknown". A generic class would require
//      RegisterService<T> to instantiate THorseJsonRpcInvokable<T>, which
//      triggers FPC 3.2.2 "Global Generic template references static symtable"
//      (global template, type param from local/method scope). Same fix as
//      FIX-GRPC-FPC-INVOKE-1 in Nghttp2.Grpc.Registry.pas.
//    - argument TValues are built against the declared parameter type handle,
//      never a wider type;
//    - one process-lifetime TRttiContext owns the TRttiMethod references;
//    - FPC needs ffi.manager (package libffi) for TRttiMethod.Invoke, imported
//      below for its initialization side effect; define JSONRPC_NO_FFI to drop
//      it if you supply another call manager;
//    - the implementing class keeps ordinary reference counting. The wrapper
//      holds an interface reference for the server's whole life, so Invoke's
//      own AddRef/Release pair cannot free the instance. Do NOT override
//      _AddRef/_Release to return -1 (the horse-grpc advice for Delphi): on
//      FPC trunk such an interface access-violates when it enters a generic
//      method, and RegisterService<T> is one. Found in the gRPC work.
//  On FPC the unit declaring the interface must carry {$M+} and
//  {$RTTI EXPLICIT METHODS([vcPublic])} inside its interface section, or
//  GetDeclaredMethods returns nothing — this unit refuses an empty interface
//  loudly rather than registering zero methods.
// ============================================================================

interface

uses
{$IF DEFINED(FPC)}
  SysUtils,
  Rtti,
  TypInfo,
{$ELSE}
  System.SysUtils,
  System.Rtti,
  System.TypInfo,
{$ENDIF}
  Horse.JsonRpc.Json,
  Horse.JsonRpc;

type
  /// Internal: how a parameter or return value crosses the JSON boundary.
  /// Public only because the generic wrapper below is declared here.
  THorseJsonRpcValueKind = (jrkNone, jrkInteger, jrkFloat, jrkBoolean, jrkString, jrkNode);

  /// Internal: one registered interface method. Owned by the server.
  THorseJsonRpcInvokable = class(THorseJsonRpcMethod)
  strict private
    // Strong IInterface reference keeps the implementor alive for the wrapper's
    // lifetime — clearer than storing a TValue, whose managed-copy semantics on
    // FPC 3.2.2 for interface payloads are not reliably documented.
    FIntf: IInterface;
    // Specific-interface TypeInfo (IGreeter, not IInterface). TRttiMethod.Invoke
    // on FPC validates the TValue's TypeInfo against the declaring interface and
    // raises "expected IGreeter but got IUnknown" if the TValue carries IInterface.
    FIntfTypeInfo: PTypeInfo;
    FMethod: TRttiMethod;
    FParams: TArray<TRttiParameter>;
    FParamKinds: TArray<THorseJsonRpcValueKind>;
    FReturnKind: THorseJsonRpcValueKind;
  public
    constructor Create(const AIntf: IInterface; const AIntfTypeInfo: PTypeInfo;
      const AMethod: TRttiMethod;
      const AParamKinds: TArray<THorseJsonRpcValueKind>; const AReturnKind: THorseJsonRpcValueKind);
    function Invoke(const ACall: THorseJsonRpcCall): TJsonNode; override;
  end;

  THorseJsonRpcRtti = class
  private
    class var FCtx: TRttiContext;
    // Non-generic worker. The generic RegisterService<T> is a shim: FPC 3.2.2
    // emits "Global Generic template references static symtable" whenever a
    // generic method body does non-trivial work with T, so we widen AImpl to
    // IInterface in the call and do everything here.
    class procedure DoRegisterService(const AServer: THorseJsonRpcServer;
      const AImpl: IInterface; const ATypeInfo: PTypeInfo; const APrefix: string);
  public
    /// Registers every method of T on AServer as APrefix + MethodName.
    /// Raises EHorseJsonRpcRegistry on an unsupported signature or a duplicate
    /// name; registration is then partial — fix the interface and restart.
    class procedure RegisterService<T: IInvokable>(const AServer: THorseJsonRpcServer; const AImpl: T; const APrefix: string = '');
  end;

implementation

{$IF DEFINED(FPC) AND NOT DEFINED(JSONRPC_NO_FFI) AND NOT DEFINED(JSONRPC_NO_RTTI)}
uses
  { Imported for its INITIALIZATION SIDE EFFECT only. FPC registers no
    function-call manager by default, so TRttiMethod.Invoke raises
    "ENotImplemented: Invoke functionality is not implemented on this
    platform. Use external managers, e.g. ffi.manager." ffi.manager (FPC
    package libffi) installs a libffi-backed one. Build with
    -Fu<fpc-units>/libffi and ship libffi (Ubuntu libffi8, Windows libffi.dll). }
  ffi.manager;
{$ENDIF}

{ Shared helpers }

function KindName(const AKind: THorseJsonRpcValueKind): string;
begin
  case AKind of
    jrkInteger: Result := 'an integer';
    jrkFloat:   Result := 'a number';
    jrkBoolean: Result := 'a boolean';
    jrkString:  Result := 'a string';
    jrkNode:    Result := 'a JSON value of the declared node class';
  else
    Result := 'nothing';
  end;
end;

/// Maps a declared Pascal type to a value kind. False = unsupported.
function Classify(const AType: TRttiType; out AKind: THorseJsonRpcValueKind): Boolean;
begin
  Result := False;
  AKind := jrkNone;
  if AType = nil then
    Exit;
  case AType.TypeKind of
    tkInteger, tkInt64{$IF DEFINED(FPC)}, tkQWord{$ENDIF}:
      begin
        AKind := jrkInteger;
        Result := True;
      end;
    tkEnumeration:
      begin
        // Delphi files Boolean under tkEnumeration; any other enum is refused.
        if AType.Handle = TypeInfo(Boolean) then
        begin
          AKind := jrkBoolean;
          Result := True;
        end;
      end;
{$IF DEFINED(FPC)}
    tkBool:
      begin
        AKind := jrkBoolean;
        Result := True;
      end;
{$ENDIF}
    tkFloat:
      begin
        if (AType.Handle = TypeInfo(Double)) or (AType.Handle = TypeInfo(Single)) or
           (AType.Handle = TypeInfo(Extended)) or (AType.Handle = TypeInfo(Currency)) then
        begin
          AKind := jrkFloat;
          Result := True;
        end;
      end;
    tkUString, tkLString, tkWString, tkString{$IF DEFINED(FPC)}, tkAString{$ENDIF}:
      begin
        // Only the default `string` type: TValue.From<string> must match the
        // declared handle exactly for FPC's Invoke to accept the argument.
        if AType.Handle = TypeInfo(string) then
        begin
          AKind := jrkString;
          Result := True;
        end;
      end;
    tkClass:
      begin
        if (AType is TRttiInstanceType) and
           TRttiInstanceType(AType).MetaclassType.InheritsFrom(TJsonNode) then
        begin
          AKind := jrkNode;
          Result := True;
        end;
      end;
  end;
end;

/// JSON node -> TValue of the declared parameter type. False = mismatch.
function JsonToValue(const ANode: TJsonNode; const AType: TRttiType;
  const AKind: THorseJsonRpcValueKind; out AValue: TValue): Boolean;
var
  LDouble: Double;
  LObj: TObject;
begin
  Result := False;
  case AKind of
    jrkInteger:
      begin
        if not JsonIsIntegral(ANode) then
          Exit;
        AValue := TValue.FromOrdinal(AType.Handle, JsonAsInt64(ANode));
        Result := True;
      end;
    jrkFloat:
      begin
        if JsonKind(ANode) <> jnkNumber then
          Exit;
        LDouble := JsonAsDouble(ANode);
        if AType.Handle = TypeInfo(Single) then
          AValue := TValue.From<Single>(LDouble)
        else if AType.Handle = TypeInfo(Extended) then
          AValue := TValue.From<Extended>(LDouble)
        else if AType.Handle = TypeInfo(Currency) then
          AValue := TValue.From<Currency>(LDouble)
        else
          AValue := TValue.From<Double>(LDouble);
        Result := True;
      end;
    jrkBoolean:
      begin
        if JsonKind(ANode) <> jnkBoolean then
          Exit;
        AValue := TValue.FromOrdinal(AType.Handle, Ord(JsonAsBoolean(ANode)));
        Result := True;
      end;
    jrkString:
      begin
        if JsonKind(ANode) <> jnkString then
          Exit;
        AValue := TValue.From<string>(JsonAsString(ANode));
        Result := True;
      end;
    jrkNode:
      begin
        // The handler receives the parsed node itself, non-owning. The node
        // must be an instance of the declared class (TJSONObject parameter,
        // object sent) — checked here so the handler can cast blindly.
        if not ANode.InheritsFrom(TRttiInstanceType(AType).MetaclassType) then
          Exit;
        LObj := ANode;
        TValue.Make(@LObj, AType.Handle, AValue);
        Result := True;
      end;
  end;
end;

/// Return TValue -> JSON node the dispatcher will own. nil = null.
function ValueToJson(const AValue: TValue; const AKind: THorseJsonRpcValueKind): TJsonNode;
begin
  Result := nil;
  case AKind of
    jrkInteger: Result := JsonNewInt64(AValue.AsOrdinal);
    jrkFloat:   Result := JsonNewDouble(AValue.AsExtended);
    jrkBoolean: Result := JsonNewBoolean(AValue.AsBoolean);
    jrkString:  Result := JsonNewString(AValue.AsString);
    jrkNode:
      begin
        if (not AValue.IsEmpty) and (AValue.AsObject <> nil) then
          Result := TJsonNode(AValue.AsObject);
      end;
  end;
end;

function FindNamed(const AObject: TJsonObjectNode; const AName: string): TJsonNode;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to JsonObjectCount(AObject) - 1 do
    if SameText(JsonObjectName(AObject, I), AName) then
    begin
      Result := JsonObjectValue(AObject, I);
      Exit;
    end;
end;

procedure RaiseInvalidParams(const ADetail: string);
begin
  raise EHorseJsonRpcError.Create(JSONRPC_INVALID_PARAMS, 'Invalid params', JsonNewString(ADetail));
end;

{ THorseJsonRpcInvokable }

constructor THorseJsonRpcInvokable.Create(const AIntf: IInterface; const AIntfTypeInfo: PTypeInfo;
  const AMethod: TRttiMethod;
  const AParamKinds: TArray<THorseJsonRpcValueKind>; const AReturnKind: THorseJsonRpcValueKind);
begin
  inherited Create;
  FIntf := AIntf;                   // refcount++
  FIntfTypeInfo := AIntfTypeInfo;
  FMethod := AMethod;
  FParams := AMethod.GetParameters;
  // Own copy: the caller reuses its array across methods.
  FParamKinds := Copy(AParamKinds);
  FReturnKind := AReturnKind;
end;

function THorseJsonRpcInvokable.Invoke(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LArgs: array of TValue;
  LArr: TJsonArrayNode;
  LObj: TJsonObjectNode;
  LNode: TJsonNode;
  LIntfVal: TValue;
  LResult: TValue;
  I: Integer;
begin
  SetLength(LArgs, Length(FParams));
  LArr := ACall.ParamsAsArray;
  LObj := ACall.ParamsAsObject;

  if ACall.Params = nil then
  begin
    if Length(FParams) <> 0 then
      RaiseInvalidParams(Format('%s expects %d parameter(s), none were sent', [FMethod.Name, Length(FParams)]));
  end
  else if LArr <> nil then
  begin
    // by-position (spec 4.2)
    if JsonArrayCount(LArr) <> Length(FParams) then
      RaiseInvalidParams(Format('%s expects %d positional parameter(s), got %d',
        [FMethod.Name, Length(FParams), JsonArrayCount(LArr)]));
    for I := 0 to Length(FParams) - 1 do
      if not JsonToValue(JsonArrayItem(LArr, I), FParams[I].ParamType, FParamKinds[I], LArgs[I]) then
        RaiseInvalidParams(Format('parameter %d (%s) of %s expects %s',
          [I, FParams[I].Name, FMethod.Name, KindName(FParamKinds[I])]));
  end
  else
  begin
    // by-name (spec 4.2); members that match no parameter are ignored
    for I := 0 to Length(FParams) - 1 do
    begin
      LNode := FindNamed(LObj, FParams[I].Name);
      if LNode = nil then
        RaiseInvalidParams(Format('%s: missing named parameter "%s"', [FMethod.Name, FParams[I].Name]));
      if not JsonToValue(LNode, FParams[I].ParamType, FParamKinds[I], LArgs[I]) then
        RaiseInvalidParams(Format('parameter "%s" of %s expects %s',
          [FParams[I].Name, FMethod.Name, KindName(FParamKinds[I])]));
    end;
  end;

  // FIntf is a live class field — @FIntf points to a stable slot. FIntfTypeInfo
  // is the SPECIFIC interface's TypeInfo (not IInterface); TRttiMethod.Invoke
  // uses it for the Self-arg type check (see delphi-fpc-compat §20).
  TValue.Make(@FIntf, FIntfTypeInfo, LIntfVal);
  LResult := FMethod.Invoke(LIntfVal, LArgs);
  Result := ValueToJson(LResult, FReturnKind);
end;

{ THorseJsonRpcRtti }

class procedure THorseJsonRpcRtti.RegisterService<T>(const AServer: THorseJsonRpcServer; const AImpl: T; const APrefix: string);
begin
{$IFDEF JSONRPC_NO_RTTI}
  // FPC 3.2.2: TRttiMethod.Invoke on an interface raises EInvocationError at
  // run time, and the §20 generic-holder fix is unreachable because 3.2.2
  // cannot compile `FIntf: T` ("Global Generic template references static
  // symtable"). Register procedural handlers via AServer.RegisterMethod
  // instead, or upgrade to FPC 3.3.1+ or Delphi.
  raise EHorseJsonRpcRegistry.Create(
    'RegisterService<T> requires FPC 3.3.1+ or Delphi — on FPC 3.2.2 the RTTI ' +
    'dispatch path is compiled out (define JSONRPC_NO_RTTI is auto-set). ' +
    'Register procedural handlers with AServer.RegisterMethod instead.');
{$ELSE}
  // Keep this body minimal. Any non-trivial generic body makes FPC 3.2.2 emit
  // "Global Generic template references static symtable". The widening from
  // T (T: IInvokable) to IInterface happens at the call boundary — an implicit
  // conversion, not a cast expression — which the generic specializer handles.
  DoRegisterService(AServer, AImpl, TypeInfo(T), APrefix);
{$ENDIF}
end;

class procedure THorseJsonRpcRtti.DoRegisterService(const AServer: THorseJsonRpcServer;
  const AImpl: IInterface; const ATypeInfo: PTypeInfo; const APrefix: string);
var
  LIntfType: TRttiInterfaceType;
  LMethods: TArray<TRttiMethod>;
  LMethod: TRttiMethod;
  LParams: TArray<TRttiParameter>;
  LKinds: TArray<THorseJsonRpcValueKind>;
  LReturnKind: THorseJsonRpcValueKind;
  LWrapper: THorseJsonRpcInvokable;
  I: Integer;
begin
  if AServer = nil then
    raise EHorseJsonRpcRegistry.Create('RegisterService<T>: server is nil');
  if ATypeInfo = nil then
    raise EHorseJsonRpcRegistry.Create('RegisterService<T>: no RTTI for T (declare the interface in a unit with {$M+})');

  // `as` raises EInvalidCast when T is not an interface type — message enough.
  LIntfType := FCtx.GetType(ATypeInfo) as TRttiInterfaceType;

  LMethods := LIntfType.GetDeclaredMethods;
  if Length(LMethods) = 0 then
    raise EHorseJsonRpcRegistry.CreateFmt(
      'RegisterService<%s>: the interface exposes no methods via RTTI - declare it in a unit with {$M+} ' +
      '(and, on FPC, {$RTTI EXPLICIT METHODS([vcPublic])} inside the interface section)',
      [LIntfType.Name]);

  for LMethod in LMethods do
  begin
    LParams := LMethod.GetParameters;
    SetLength(LKinds, Length(LParams));
    for I := 0 to Length(LParams) - 1 do
    begin
      if (pfVar in LParams[I].Flags) or (pfOut in LParams[I].Flags) then
        raise EHorseJsonRpcRegistry.CreateFmt(
          'RegisterService<%s>: %s parameter "%s" is var/out - JSON-RPC has no out-parameters, return a value instead',
          [LIntfType.Name, LMethod.Name, LParams[I].Name]);
      if not Classify(LParams[I].ParamType, LKinds[I]) then
        raise EHorseJsonRpcRegistry.CreateFmt(
          'RegisterService<%s>: %s parameter "%s" has an unsupported type (see the unit header for the supported set)',
          [LIntfType.Name, LMethod.Name, LParams[I].Name]);
    end;

    if LMethod.ReturnType = nil then
      LReturnKind := jrkNone
    else if not Classify(LMethod.ReturnType, LReturnKind) then
      raise EHorseJsonRpcRegistry.CreateFmt(
        'RegisterService<%s>: %s has an unsupported return type (see the unit header for the supported set)',
        [LIntfType.Name, LMethod.Name]);

    LWrapper := THorseJsonRpcInvokable.Create(AImpl, ATypeInfo, LMethod, LKinds, LReturnKind);
    AServer.RegisterMethod(APrefix + LMethod.Name, LWrapper);   // server owns LWrapper, also on failure
  end;
end;

initialization
  THorseJsonRpcRtti.FCtx := TRttiContext.Create;

finalization
  THorseJsonRpcRtti.FCtx.Free;

end.
