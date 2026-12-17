%% @doc Desktop actions on the desktop variant of the Docker computer
%% (COMPUTER_DESKTOP=true; not in OpenMuse, whose desktop is E2B). The
%% action schema, receipt lines, input and screenshot sequence follow
%% OpenMuse computer-e2b-desktop.ts (`desktopActionSchema`,
%% `describeDesktopAction`, `desktopInput`, `actionScript`) and the service
%% part of computer.ts (`desktopAction`, `latestScreenshot`); the commands
%% run with `docker exec` instead of the E2B SDK.
%%
%% Everything is argv: a fixed bash script gets the xdotool arguments as
%% positional parameters (`muse_docker:desktop_args/3`), so typed text and
%% key names are never part of a shell string. Input first releases every
%% modifier (exit 3: the input failed); the screenshot runs after a 0.5 s
%% settle in a second exec (exit 4: the screenshot failed) and comes back as
%% base64 on stdout.
%%
%% Actions run under the computer lease and leave receipts of kind
%% `computer-desktop-actions`, apart from the command receipts. The intent is
%% persisted as `interrupted` before input is dispatched, so a crash never
%% erases uncertain input; a repeated idempotency key returns the stored
%% receipt and never sends input again. Only the latest screenshot is kept:
%% `${DATA_DIR}/desktop-screens/<sha256hex(owner)>.jpg` (written to
%% `<receiptId>.tmp`, then renamed) with the record
%% `computer-desktop-screens/latest`.
%%
%% M14 (not in OpenMuse; ideas from freefall): `inspect` lists the
%% interactive elements of the visible windows through AT-SPI
%% (/opt/openmuse/a11y.py) as numbered elements, kept per computer in
%% `computer-desktop-elements`; an action may name `element` instead of
%% `coordinate`, and the element is re-read (role and name must still match)
%% right before its input. `actions` runs up to 10 input steps in one call
%% with one screenshot at the end. After input the screenshot waits until the
%% screen is stable (two equal low-quality probes, at most ~2.5 s) instead
%% of a fixed second; with `skip_unchanged` (the agent tool) a screenshot
%% equal to the latest one is not sent or stored again. `zoom` returns an
%% enlarged crop. New actions: triple_click, middle_click, left_click_drag,
%% left_mouse_down, left_mouse_up.
%%
%% `frame/1` is a live frame for the API: a screenshot without input, lease
%% or receipt, never stored. The computer page's live view is `vnc/2`.
%%
%% Every function takes a computer `muse_computer:ref()`. The legacy
%% computer keeps the names above; a pool computer's latest screenshot is
%% `computer-desktop-screens/latest:<computerId>` and
%% `<sha256hex(owner)>-<computerId>.jpg` and its receipts carry
%% `computerId`. Every signed URL adds `&computer=<computerId>` (outside the
%% signature, which proves the owner; the route only serves that owner's
%% computers).
-module(muse_computer_desktop).

-export([enabled/0, status/1, forget/1,
         desktop_action/2, desktop_action/3,
         latest_screenshot/1, latest_screenshot/2, frame/1, vnc/2,
         screenshot_url/2, frame_url/1,
         action_schema/0, describe_action/1, input_argv/1,
         input_script/0, shot_script/2, settle_script/1, zoom_script/2, a11y_script/0,
         format_elements/1, resolution/0]).

-export_type([shot/0, action/0]).

-define(ERR(Status, Msg), throw({?MODULE, Status, Msg})).
-define(ACTIONS, <<"computer-desktop-actions">>).
-define(SCREENS, <<"computer-desktop-screens">>).
-define(ELEMENTS, <<"computer-desktop-elements">>).
-define(MIME, <<"image/jpeg">>).
-define(WIDTH, 1280).
-define(HEIGHT, 800).
-define(SHOT_FILE, <<"/tmp/openmuse-screenshot.jpg">>).
-define(FRAME_FILE, <<"/tmp/openmuse-frame.jpg">>).
-define(PROBE_FILE, <<"/tmp/openmuse-probe.jpg">>).
-define(ZOOM_FILE, <<"/tmp/openmuse-zoom.jpg">>).
-define(A11Y, <<"/opt/openmuse/a11y.py">>).
-define(ZOOM_PY, <<"/opt/openmuse/zoom.py">>).
-define(MAX_STEPS, 10).
%% stability probes after input (0.15 s apart) and between batch steps
-define(SETTLE_PROBES, 12).
-define(STEP_PROBES, 5).
-define(SCREENSHOT_PATH, <<"/api/computer/desktop/screenshot">>).
-define(RELEASE_MODIFIERS, <<"xdotool keyup Shift_L Shift_R Control_L Control_R Alt_L Alt_R "
                             "Super_L Super_R Meta_L Meta_R ISO_Level3_Shift">>).
-define(INTENT, <<"Desktop input is being dispatched; its outcome is unknown until confirmed. "
                  "Inspect a fresh screenshot before repeating the action; do not "
                  "automatically retry it.">>).
-define(UNCERTAIN, <<"The desktop input outcome is unknown: it may already have been performed. "
                     "Inspect a fresh screenshot before repeating the action; do not "
                     "automatically retry it.">>).
-define(NO_SHOT, <<"Action performed; the screenshot could not be taken. Take a screenshot "
                   "before retrying the action.">>).
-define(SHOT_FAILED, <<"The desktop screenshot failed">>).
-define(NOT_ENABLED, <<"This computer has no desktop. Set COMPUTER_DESKTOP=true and build "
                       "the desktop computer image.">>).
-define(ACTION_NAMES, [<<"screenshot">>, <<"left_click">>, <<"double_click">>, <<"right_click">>,
                       <<"mouse_move">>, <<"type">>, <<"key">>, <<"scroll">>, <<"wait">>,
                       <<"triple_click">>, <<"middle_click">>, <<"left_click_drag">>,
                       <<"left_mouse_down">>, <<"left_mouse_up">>, <<"zoom">>, <<"inspect">>]).
%% actions that send no input: never a batch step
-define(NO_INPUT, [<<"screenshot">>, <<"zoom">>, <<"inspect">>]).
%% actions that may name an inspected element instead of a coordinate
-define(ELEMENT_ACTIONS, [<<"left_click">>, <<"double_click">>, <<"triple_click">>, <<"right_click">>,
                          <<"middle_click">>, <<"mouse_move">>, <<"scroll">>, <<"type">>]).
-define(STEP_FIELDS, [<<"coordinate">>, <<"element">>, <<"start_coordinate">>, <<"region">>, <<"text">>,
                      <<"scroll_direction">>, <<"scroll_amount">>, <<"duration">>]).

-type error() :: {error, {pos_integer(), binary()}}.
-type action() :: #{binary() => term()}.
%% M14 keys: `unchanged` (the receipt whose screenshot is still the screen;
%% no image), `elements` (inspect), `zoom` (#{region, factor}), `stored`
%% (false: the image is not the computer's latest screenshot).
-type shot() :: #{receipt := map(), width := pos_integer(), height := pos_integer(),
                  image := binary(), mime_type := binary(), data := binary(),
                  uncertain := boolean(), warning := binary() | undefined,
                  unchanged => binary(), elements => [map()], zoom => map(),
                  stored => boolean()}.

%% @doc COMPUTER_DESKTOP: the desktop variant is configured.
-spec enabled() -> boolean().
enabled() ->
    muse_config:get(computer_desktop, false) =:= true.

%% @doc What the desktop page needs: the computer status, the screen size
%% and the latest screenshot (a signed same-origin URL, or null).
-spec status(muse_computer:ref()) -> {ok, map()} | error().
status(Ref) ->
    guard(fun() ->
                  desktop_only(),
                  #{<<"status">> := Status} = Snapshot = muse_computer:snapshot(Ref),
                  Latest = muse_store:get(muse_computer:owner(Ref), ?SCREENS, latest_id(Ref)),
                  Base = #{<<"status">> => Status,
                           <<"running">> => Status =:= <<"running">>,
                           <<"width">> => ?WIDTH, <<"height">> => ?HEIGHT,
                           <<"screenshot">> => null, <<"takenAt">> => null},
                  Shot = case Latest of
                             #{<<"receiptId">> := Id} ->
                                 Base#{<<"screenshot">> => screenshot_url(Ref, Id),
                                       <<"receiptId">> => Id,
                                       <<"takenAt">> => maps:get(<<"takenAt">>, Latest, null)};
                             _ -> Base
                         end,
                  {ok, case Snapshot of
                           #{<<"message">> := Msg} -> Shot#{<<"message">> => Msg};
                           _ -> Shot
                       end}
          end).

-spec desktop_action(muse_computer:ref(), term()) -> {ok, shot()} | error().
desktop_action(Ref, Raw) ->
    desktop_action(Ref, Raw, #{}).

%% @doc One screenshot, click, key or typing action on the running desktop,
%% recorded as a receipt. A stopped computer fails unless `auto_start` (the
%% agent tool; not in OpenMuse) starts it first, after validation.
-spec desktop_action(muse_computer:ref(), term(),
                     #{idempotency_key => binary(), auto_start => boolean(),
                       skip_unchanged => boolean()}) -> {ok, shot()} | error().
desktop_action(Ref, Raw, Opts) ->
    guard(fun() ->
                  desktop_only(),
                  Schema = action_schema(),
                  Action = case muse_validate:parse(Schema, Raw) of
                               {ok, A} -> A;
                               {error, {S0, M0}} -> ?ERR(S0, M0)
                           end,
                  Key = maps:get(idempotency_key, Opts, undefined),
                  Id = case Key of
                           undefined -> muse_ids:uuid();
                           _ -> muse_ids:sha256hex(<<"computer-desktop-action:", Key/binary>>)
                       end,
                  %% The receipt line truncates typed text, so bind the complete validated input.
                  Hash = muse_ids:sha256hex(muse_json:encode(muse_validate:ordered(Schema, Action))),
                  case maps:get(auto_start, Opts, false) of
                      true -> unwrap_ok(muse_computer:ensure_running(Ref));
                      false -> ok
                  end,
                  Skip = maps:get(skip_unchanged, Opts, false),
                  case muse_computer:locked(Ref, fun() -> act(Ref, Action, Id, Key, Hash, Skip) end) of
                      {error, {S, M}} -> ?ERR(S, M);
                      Shot -> {ok, Shot}
                  end
          end).

-spec latest_screenshot(muse_computer:ref()) -> {ok, #{mime_type := binary(), bytes := binary()}} | error().
latest_screenshot(Ref) ->
    latest_screenshot(Ref, undefined).

%% @doc The latest desktop screenshot, or the one `ReceiptId` took if it is
%% still the latest (404 `No desktop screenshot yet` otherwise).
-spec latest_screenshot(muse_computer:ref(), binary() | undefined) ->
    {ok, #{mime_type := binary(), bytes := binary()}} | error().
latest_screenshot(Ref, ReceiptId) ->
    guard(fun() -> desktop_only(), {ok, screenshot(Ref, ReceiptId)} end).

%% @doc A fresh screenshot for the page's live view: no input, no lease, no
%% receipt, not stored. 409 when the computer is stopped.
-spec frame(muse_computer:ref()) -> {ok, #{mime_type := binary(), bytes := binary()}} | error().
frame(Ref) ->
    guard(fun() ->
                  desktop_only(),
                  case muse_computer:require_enabled() of
                      ok -> ok;
                      {error, {S0, M0}} -> ?ERR(S0, M0)
                  end,
                  Session = unwrap(muse_computer_docker:running(Ref)),
                  case capture(Session, false, ?FRAME_FILE) of
                      {ok, Image} -> {ok, #{mime_type => ?MIME, bytes => Image}};
                      error -> ?ERR(502, ?SHOT_FAILED)
                  end
          end).

%% @doc The `docker exec` argv of a live view of the running desktop (not
%% in OpenMuse; muse_vnc_handler streams it to the computer page's noVNC):
%% the whole 1280x800 screen, watching only unless `control`, when the
%% viewer's mouse and keys reach the desktop (outside the lease and the
%% receipts: a person, not the agent). 409 when the computer is stopped.
-spec vnc(muse_computer:ref(), #{control := boolean()}) -> {ok, [binary()]} | error().
vnc(Ref, #{control := Control}) ->
    guard(fun() ->
                  desktop_only(),
                  case muse_computer:require_enabled() of
                      ok -> ok;
                      {error, {S0, M0}} -> ?ERR(S0, M0)
                  end,
                  #{container := Container} = unwrap(muse_computer_docker:running(Ref)),
                  {ok, muse_docker:vnc_args(Container, #{view_only => not Control})}
          end).

%% @doc A same-origin signed URL of the screenshot `ReceiptId` took (for
%% `<img>` tags, which cannot send a Bearer header).
-spec screenshot_url(muse_computer:ref(), binary()) -> binary().
screenshot_url(Ref, ReceiptId) ->
    <<(signed(Ref))/binary,
      "&receipt=", (muse_signing:encode_uri_component(ReceiptId))/binary>>.

%% @doc A same-origin signed URL of a live frame (`frame/1`).
-spec frame_url(muse_computer:ref()) -> binary().
frame_url(Ref) ->
    <<(signed(Ref))/binary, "&live=1">>.

%% @doc Drop the computer's desktop receipts and latest screenshot (pool
%% delete).
-spec forget(muse_computer:ref()) -> ok.
forget(Ref) ->
    Owner = muse_computer:owner(Ref),
    _ = [muse_store:remove(Owner, ?ACTIONS, Id)
         || R = #{<<"id">> := Id} <- muse_store:list(Owner, ?ACTIONS), muse_computer:belongs(Ref, R)],
    muse_store:remove(Owner, ?SCREENS, latest_id(Ref)),
    muse_store:remove(Owner, ?ELEMENTS, latest_id(Ref)),
    _ = file:delete(filename:join(screens_dir(), blob(Ref))),
    ok.

-spec resolution() -> {pos_integer(), pos_integer()}.
resolution() -> {?WIDTH, ?HEIGHT}.

%% @doc `desktopActionSchema`: one GUI action shaped like Anthropic's
%% computer-use tool, or (M14) `actions`, a batch of input steps.
%% Coordinates are native screenshot pixels.
-spec action_schema() -> muse_validate:schema().
action_schema() ->
    {refine, {object, action_fields(optional)
                      ++ [{<<"actions">>,
                           {optional, {desc, <<"Instead of action: up to 10 input steps run in order "
                                               "(each an object with action and its fields; not "
                                               "screenshot, zoom or inspect), one screenshot at the end">>,
                                       {array, step_schema(), #{min => 1, max => ?MAX_STEPS}}}}}]},
     fun refine_top/1}.

step_schema() ->
    {refine, {object, action_fields(required)}, fun refine_step/1}.

%% @doc `describeDesktopAction`: the receipt line, e.g.
%% `desktop left_click (640, 400)`; a batch joins its steps with `; `.
-spec describe_action(action()) -> binary().
describe_action(#{<<"actions">> := Steps}) ->
    iolist_to_binary([<<"desktop ">>, lists:join(<<"; ">>, [describe_step(S) || S <- Steps])]);
describe_action(A) ->
    <<"desktop ", (describe_step(A))/binary>>.

describe_step(A = #{<<"action">> := Action}) ->
    Parts = [Action,
             case A of
                 #{<<"element">> := N} -> <<"#", (integer_to_binary(N))/binary>>;
                 _ -> false
             end,
             case A of
                 #{<<"start_coordinate">> := S} -> <<(point(S))/binary, " ->">>;
                 _ -> false
             end,
             case A of
                 #{<<"coordinate">> := C} -> point(C);
                 _ -> false
             end,
             case A of
                 #{<<"region">> := R} -> <<"[", (iolist_to_binary(lists:join(<<", ">>, [num(V) || V <- R])))/binary, "]">>;
                 _ -> false
             end,
             case A of
                 #{<<"text">> := T} when T =/= <<>> -> muse_json:encode(muse_js:slice(T, 200));
                 _ -> false
             end,
             case A of
                 #{<<"scroll_direction">> := D} ->
                     <<D/binary, " ", (num(maps:get(<<"scroll_amount">>, A, 3)))/binary>>;
                 _ -> false
             end,
             case Action of
                 <<"wait">> -> <<(num(maps:get(<<"duration">>, A, 1)))/binary, "s">>;
                 _ -> false
             end],
    iolist_to_binary(lists:join(<<" ">>, [P || P <- Parts, P =/= false])).

point([X, Y]) -> <<"(", (num(X))/binary, ", ", (num(Y))/binary, ")">>.

%% @doc `desktopInput` as argv: the xdotool (or sleep) command of one
%% action, `undefined` for one that sends no input (screenshot, zoom,
%% inspect). The text of `type` and the key names of `key` are single
%% elements after `--`. An `element` must have been resolved to a
%% `coordinate` first; `type` at a coordinate clicks there before typing.
-spec input_argv(action()) -> [binary()] | undefined.
input_argv(A = #{<<"action">> := Action}) ->
    At = case A of
             %% not `--sync`: xdotool then waits for a motion event, and a move to
             %% where the pointer already is never sends one (15 s hang, M14)
             #{<<"coordinate">> := [X, Y]} -> [<<"mousemove">>, num(X), num(Y), <<"sleep">>, <<"0.05">>];
             _ -> []
         end,
    X11 = fun(Args) -> [<<"xdotool">> | Args] end,
    case Action of
        <<"screenshot">> -> undefined;
        <<"zoom">> -> undefined;
        <<"inspect">> -> undefined;
        <<"left_click">> -> X11(At ++ [<<"click">>, <<"1">>]);
        <<"double_click">> -> X11(At ++ [<<"click">>, <<"--repeat">>, <<"2">>, <<"--delay">>, <<"120">>, <<"1">>]);
        <<"triple_click">> -> X11(At ++ [<<"click">>, <<"--repeat">>, <<"3">>, <<"--delay">>, <<"100">>, <<"1">>]);
        <<"right_click">> -> X11(At ++ [<<"click">>, <<"3">>]);
        <<"middle_click">> -> X11(At ++ [<<"click">>, <<"2">>]);
        <<"mouse_move">> -> X11(At);
        <<"left_mouse_down">> -> X11(At ++ [<<"mousedown">>, <<"1">>]);
        <<"left_mouse_up">> -> X11(At ++ [<<"mouseup">>, <<"1">>]);
        <<"left_click_drag">> ->
            [SX, SY] = maps:get(<<"start_coordinate">>, A),
            X11([<<"mousemove">>, num(SX), num(SY), <<"sleep">>, <<"0.05">>, <<"mousedown">>, <<"1">>,
                 <<"sleep">>, <<"0.1">>]
                ++ At ++ [<<"sleep">>, <<"0.1">>, <<"mouseup">>, <<"1">>]);
        <<"type">> ->
            Focus = case At of
                        [] -> [];
                        _ -> At ++ [<<"click">>, <<"1">>, <<"sleep">>, <<"0.3">>]
                    end,
            X11(Focus ++ [<<"type">>, <<"--delay">>, <<"12">>, <<"--">>, maps:get(<<"text">>, A)]);
        <<"key">> ->
            X11([<<"key">>, <<"--">> | key_names(maps:get(<<"text">>, A))]);
        <<"scroll">> ->
            Button = case maps:get(<<"scroll_direction">>, A, <<"down">>) of
                         <<"up">> -> <<"4">>;
                         <<"down">> -> <<"5">>;
                         <<"left">> -> <<"6">>;
                         <<"right">> -> <<"7">>
                     end,
            X11(At ++ [<<"click">>, <<"--repeat">>, num(maps:get(<<"scroll_amount">>, A, 3)), Button]);
        <<"wait">> -> [<<"sleep">>, num(maps:get(<<"duration">>, A, 1))]
    end.

%% @doc The fixed input script: `"$@"` is the argv of `input_argv/1`, and
%% only xdotool and sleep may run. xdotool input releases every modifier
%% first (a modifier left held turns every later click and key into a
%% shortcut). Exit 3: the input failed.
-spec input_script() -> binary().
input_script() ->
    lines([<<"case \"$1\" in xdotool|sleep) ;; *) exit 2 ;; esac">>,
           <<"[ \"$1\" = xdotool ] && ", ?RELEASE_MODIFIERS/binary>>,
           <<"\"$@\" || exit 3">>]).

%% @doc OpenMuse `actionScript`: after input (`AfterInput`) wait until the
%% screen is stable (`settle_lines/1`; OpenMuse sleeps a fixed second), then
%% a JPEG screenshot to `File`, printed as base64 (exit 4: the screenshot
%% failed).
-spec shot_script(boolean(), binary()) -> binary().
shot_script(AfterInput, File) ->
    Settle = case AfterInput of
                 true -> settle_lines(?SETTLE_PROBES);
                 false -> []
             end,
    lines(Settle ++ [<<"scrot --pointer --quality 80 --overwrite ", File/binary, " || exit 4">>,
                     <<"base64 -w0 ", File/binary, " || exit 4">>]).

%% @doc Wait until two low-quality probes 0.15 s apart are equal (identical
%% pixels give identical JPEG bytes), at most `Probes` probes; a failed
%% probe ends the wait. The pointer is left out so a blinking caret, not
%% the pointer, is the only usual noise.
-spec settle_script(pos_integer()) -> binary().
settle_script(Probes) ->
    lines(settle_lines(Probes)).

settle_lines(Probes) ->
    [<<"sleep 0.15">>,
     <<"p=; i=0">>,
     <<"while [ \"$i\" -lt ", (integer_to_binary(Probes))/binary, " ]; do">>,
     <<"  scrot --quality 10 --overwrite ", ?PROBE_FILE/binary, " 2>/dev/null || break">>,
     <<"  h=$(cksum < ", ?PROBE_FILE/binary, ")">>,
     <<"  [ \"$h\" = \"$p\" ] && break">>,
     <<"  p=$h; i=$((i + 1)); sleep 0.15">>,
     <<"done">>].

%% @doc M14 `zoom`: the region `[X0, Y0, X1, Y1]` cropped at screen
%% resolution, enlarged by /opt/openmuse/zoom.py, printed as `WxH FACTOR`
%% and the base64 JPEG on the next line (exit 4: it failed).
-spec zoom_script([non_neg_integer()], binary()) -> binary().
zoom_script([X0, Y0, X1, Y1], File) ->
    Box = iolist_to_binary(lists:join(<<",">>, [num(V) || V <- [X0, Y0, X1 - X0, Y1 - Y0]])),
    lines([<<"scrot --autoselect ", Box/binary, " --quality 90 --overwrite ", File/binary, " || exit 4">>,
           <<"/usr/bin/python3 -I ", ?ZOOM_PY/binary, " ", File/binary, " || exit 4">>,
           <<"base64 -w0 ", File/binary, " || exit 4">>]).

%% @doc M14: run /opt/openmuse/a11y.py with the arguments (`list`, or
%% `verify PATH`); it prints one JSON object.
-spec a11y_script() -> binary().
a11y_script() ->
    <<"exec /usr/bin/python3 -I ", ?A11Y/binary, " \"$@\"">>.

%% Internal

guard(Fun) ->
    try
        Fun()
    catch
        throw:{?MODULE, Status, Msg} -> {error, {Status, Msg}}
    end.

unwrap({ok, V}) -> V;
unwrap({error, {S, M}}) -> ?ERR(S, M).

unwrap_ok(ok) -> ok;
unwrap_ok({error, {S, M}}) -> ?ERR(S, M).

signed(Ref) ->
    Path = muse_signing:signed_path(muse_computer:owner(Ref), ?SCREENSHOT_PATH),
    <<Path/binary, "&computer=", (muse_computer:computer_id(Ref))/binary>>.

latest_id(Ref) ->
    case muse_computer:is_legacy(Ref) of
        true -> <<"latest">>;
        false -> <<"latest:", (muse_computer:computer_id(Ref))/binary>>
    end.

%% OpenMuse `desktopOnly()`: the enabled check first.
desktop_only() ->
    enabled() orelse ?ERR(404, ?NOT_ENABLED),
    ok.

action_fields(Need) ->
    Name = case Need of
               required -> {enum, ?ACTION_NAMES};
               optional -> {optional, {enum, ?ACTION_NAMES}}
           end,
    Point = {array, {integer, #{min => 0}}, #{min => 2, max => 2}},
    [{<<"action">>, Name},
     {<<"coordinate">>,
      {optional, {desc, <<"[x, y] in screenshot pixels (the end point of left_click_drag). Clicks and "
                          "scroll without it use the pointer">>, Point}}},
     {<<"element">>,
      {optional, {desc, <<"Instead of coordinate: the number of an element from the latest inspect "
                          "(re-checked before the input)">>,
                  {integer, #{min => 1, max => 1000}}}}},
     {<<"start_coordinate">>,
      {optional, {desc, <<"[x, y] where left_click_drag presses the button">>, Point}}},
     {<<"region">>,
      {optional, {desc, <<"[x0, y0, x1, y1] for zoom: the screen rectangle to enlarge">>,
                  {array, {integer, #{min => 0}}, #{min => 4, max => 4}}}}},
     {<<"text">>,
      {optional, {desc, <<"Text for type; for key, xdotool key names or combos such as Return or ctrl+l">>,
                  {string, #{min => 1, max => 1000}}}}},
     {<<"scroll_direction">>, {optional, {enum, [<<"up">>, <<"down">>, <<"left">>, <<"right">>]}}},
     {<<"scroll_amount">>,
      {optional, {desc, <<"Wheel clicks, default 3">>, {integer, #{min => 1, max => 15}}}}},
     {<<"duration">>,
      {optional, {desc, <<"Seconds to wait, default 1">>, {number, #{min => 0.1, max => 10}}}}}].

refine_top(A) ->
    case {maps:is_key(<<"action">>, A), maps:is_key(<<"actions">>, A)} of
        {true, false} -> refine_action(A);
        {false, false} -> {error, <<"Give action, or actions for a batch">>};
        {true, true} -> {error, <<"Give either action or actions, not both">>};
        {false, true} ->
            case [K || K <- ?STEP_FIELDS, maps:is_key(K, A)] of
                [] -> ok;
                _ -> {error, <<"With actions, put the fields inside each step">>}
            end
    end.

refine_step(A = #{<<"action">> := Action}) ->
    case lists:member(Action, ?NO_INPUT) of
        true -> {error, <<Action/binary, " cannot be a batch step">>};
        false -> refine_action(A)
    end.

%% The superRefine issues, in OpenMuse order; then M14's.
refine_action(A = #{<<"action">> := Action}) ->
    Has = fun(K) -> maps:is_key(K, A) end,
    Need = fun(Field, true) -> [<<Action/binary, " needs ", Field/binary>> || not Has(Field)];
              (_, false) -> []
           end,
    Key = case A of
              #{<<"action">> := <<"key">>, <<"text">> := T} ->
                  case re:run(T, <<"^[A-Za-z0-9_+ -]+$">>, [{capture, none}]) =:= match
                      andalso not lists:any(fun xdotool_command/1, key_names(T)) of
                      true -> [];
                      false -> [<<"Use xdotool key names, e.g. ctrl+l">>]
                  end;
              _ ->
                  []
          end,
    Off = fun([X, Y]) -> X >= ?WIDTH orelse Y >= ?HEIGHT end,
    Screen = case lists:any(Off, [P || F <- [<<"coordinate">>, <<"start_coordinate">>],
                                       P <- [maps:get(F, A, [0, 0])]]) of
                 true -> [<<"The screen is 1280x800">>];
                 false -> []
             end,
    Element = case Has(<<"element">>) of
                  false -> [];
                  true ->
                      [<<"Give coordinate or element, not both">> || Has(<<"coordinate">>)]
                          ++ [<<Action/binary, " does not take element">>
                              || not lists:member(Action, ?ELEMENT_ACTIONS)]
              end,
    Region = case A of
                 #{<<"region">> := [X0, Y0, X1, Y1]} when X1 > X0 + 3, Y1 > Y0 + 3,
                                                          X1 =< ?WIDTH, Y1 =< ?HEIGHT -> [];
                 #{<<"region">> := _} ->
                     [<<"region is [x0, y0, x1, y1] inside 1280x800, at least 4x4">>];
                 _ -> []
             end,
    Issues = Need(<<"coordinate">>, Action =:= <<"mouse_move">> andalso not Has(<<"element">>))
        ++ Need(<<"text">>, Action =:= <<"type">> orelse Action =:= <<"key">>)
        ++ Need(<<"scroll_direction">>, Action =:= <<"scroll">>)
        ++ Key ++ Screen
        ++ Need(<<"start_coordinate">>, Action =:= <<"left_click_drag">>)
        ++ Need(<<"coordinate">>, Action =:= <<"left_click_drag">>)
        ++ Need(<<"region">>, Action =:= <<"zoom">>)
        ++ Element ++ Region,
    case Issues of
        [] -> ok;
        _ -> {error, iolist_to_binary(lists:join(<<"; ">>, Issues))}
    end.

num(N) -> muse_json:number(N).

key_names(Text) ->
    binary:split(Text, [<<" ">>, <<"\t">>, <<"\n">>, <<"\r">>], [global, trim_all]).

%% Not in OpenMuse: xdotool chains commands, and `key` stops at the first
%% argument that names one (case-insensitively), so `key -- shift exec rm x`
%% would run a program. Such names (and the prefixes of xdotool's command
%% families, for newer versions) are refused as key names; no X keysym
%% has these names, except the rarely used `Help`.
xdotool_command(Name) ->
    Lower = string:lowercase(Name),
    lists:member(Lower, [<<"exec">>, <<"help">>, <<"search">>, <<"selectwindow">>, <<"sleep">>,
                         <<"type">>, <<"version">>, <<"click">>])
        orelse lists:any(fun(Prefix) -> binary:longest_common_prefix([Prefix, Lower]) =:= byte_size(Prefix) end,
                         [<<"key">>, <<"mouse">>, <<"window">>, <<"get">>, <<"set_">>, <<"behave">>]).

lines(Lines) ->
    iolist_to_binary(lists:join(<<"\n">>, Lines)).

act(Ref, Action, Id, Key, Hash, Skip) ->
    Previous = case Key of
                   undefined -> undefined;
                   _ -> muse_store:get(muse_computer:owner(Ref), ?ACTIONS, Id)
               end,
    Previous =:= undefined orelse muse_computer:belongs(Ref, Previous)
        orelse ?ERR(409, <<"This operation ID already belongs to a different desktop action">>),
    case Previous of
        #{} -> replay(Ref, Previous, Hash);
        undefined -> dispatch(Ref, Action, Id, Key, Hash, Skip)
    end.

replay(Ref, Previous = #{<<"id">> := Id}, Hash) ->
    maps:get(<<"actionHash">>, Previous, undefined) =:= Hash
        orelse ?ERR(409, <<"This operation ID already belongs to a different desktop action">>),
    %% Only the latest image is retained. Never dispatch again just to refresh it.
    Screen = try screenshot(Ref, Id) catch _:_ -> undefined end,
    {Image, Mime} = case Screen of
                        #{bytes := B, mime_type := M} -> {B, M};
                        undefined -> {<<>>, ?MIME}
                    end,
    #{receipt => Previous, width => ?WIDTH, height => ?HEIGHT, image => Image, mime_type => Mime,
      data => base64:encode(Image),
      uncertain => maps:get(<<"status">>, Previous, <<>>) =:= <<"interrupted">>,
      warning => <<"This operation ID already has a receipt; no new desktop input was sent. ",
                   (case Screen of
                        undefined -> <<"Take a fresh screenshot before deciding what to do next.">>;
                        _ -> <<"The saved screenshot is attached.">>
                    end)/binary>>}.

dispatch(Ref, Action, Id, Key, Hash, Skip) ->
    Receipt0 = #{<<"id">> => Id,
                 <<"command">> => describe_action(Action),
                 <<"cwd">> => <<"/workspace">>,
                 <<"status">> => <<"succeeded">>,
                 <<"stdout">> => <<>>,
                 <<"stderr">> => <<>>,
                 <<"truncated">> => false,
                 <<"startedAt">> => muse_time:now_iso()},
    Receipt1 = case Key of
                   undefined -> Receipt0;
                   _ -> Receipt0#{<<"actionHash">> => Hash}
               end,
    Receipt = case muse_computer:is_legacy(Ref) of
                  true -> Receipt1;
                  false -> Receipt1#{<<"computerId">> => muse_computer:computer_id(Ref)}
              end,
    Owner = muse_computer:owner(Ref),
    Session = unwrap(muse_computer_docker:running(Ref)),
    %% Save intent before dispatch: a process crash must not erase uncertain input.
    Before = fun() ->
                     muse_store:put(Owner, ?ACTIONS, Receipt#{<<"status">> => <<"interrupted">>,
                                                              <<"stderr">> => ?INTENT})
             end,
    Shot = try
               perform(Ref, Session, Action, Before)
           catch
               Class:Reason:Stack ->
                   Message = case {Class, Reason} of
                                 {throw, {_, _, M}} when is_binary(M) -> M;
                                 _ -> <<"Desktop action failed">>
                             end,
                   _ = muse_store:put(Owner, ?ACTIONS,
                                      Receipt#{<<"status">> => <<"failed">>, <<"stderr">> => Message,
                                               <<"completedAt">> => muse_time:now_iso()}),
                   erlang:raise(Class, Reason, Stack)
           end,
    #{kind := Kind, image := Image0, uncertain := Uncertain, warning := Warning0} = Shot,
    Unchanged = case Skip andalso Kind =:= input andalso Image0 =/= <<>> of
                    true -> same_as_latest(Ref, Image0);
                    false -> undefined
                end,
    Image = case Unchanged of
                undefined -> Image0;
                _ -> <<>>
            end,
    Stored = Image =/= <<>> andalso Kind =/= zoom,
    Done = muse_time:now_iso(),
    Saved0 = Receipt#{<<"status">> => case Uncertain of
                                         true -> <<"interrupted">>;
                                         false -> <<"succeeded">>
                                     end,
                      <<"stdout">> => case Warning0 of
                                          undefined -> stdout(Shot, Unchanged);
                                          _ -> Warning0
                                      end,
                      <<"stderr">> => case {Uncertain, Warning0} of
                                          {false, _} -> <<>>;
                                          {true, undefined} -> <<"Desktop input outcome is unknown">>;
                                          {true, _} -> Warning0
                                      end,
                      <<"completedAt">> => Done},
    Saved = case Uncertain of
                true -> Saved0;
                false -> Saved0#{<<"exitCode">> => 0}
            end,
    Warning = try
                  _ = muse_store:put(Owner, ?ACTIONS, Saved),
                  case Stored of
                      true -> store_screenshot(Ref, Id, Image, Done);
                      false -> ok
                  end,
                  case Shot of
                      #{elements := Els} -> store_elements(Ref, Id, Els, Done);
                      _ -> ok
                  end,
                  Warning0
              catch
                  _:_ when Uncertain ->
                      <<Warning0/binary, " Its final receipt or screenshot could not be saved.">>;
                  _:_ ->
                      <<"Action performed; its receipt or screenshot could not be saved. "
                        "Take a screenshot before retrying the action.">>
              end,
    Result = #{receipt => Saved, width => ?WIDTH, height => ?HEIGHT, image => Image, mime_type => ?MIME,
               data => base64:encode(Image), uncertain => Uncertain, warning => Warning,
               stored => Stored},
    Extra = maps:with([elements, zoom], Shot),
    case Unchanged of
        undefined -> maps:merge(Result, Extra);
        _ -> maps:merge(Result#{unchanged => Unchanged}, Extra)
    end.

stdout(#{kind := inspect, elements := Els}, _) ->
    <<(integer_to_binary(length(Els)))/binary, " elements">>;
stdout(#{kind := zoom, zoom := #{<<"region">> := R, <<"factor">> := F}}, _) ->
    <<"Zoom [", (iolist_to_binary(lists:join(<<", ">>, [num(V) || V <- R])))/binary, "] x",
      (integer_to_binary(F))/binary>>;
stdout(_, Unchanged) when is_binary(Unchanged) ->
    <<"Screen unchanged since receipt ", Unchanged/binary>>;
stdout(_, _) ->
    <<"Screenshot ", (integer_to_binary(?WIDTH))/binary, "x", (integer_to_binary(?HEIGHT))/binary>>.

%% OpenMuse `act`: the input (if any), then the screenshot. Throws when
%% nothing was sent and the screenshot fails; after input the result
%% reports the failure instead. M14: inspect and zoom send no input either;
%% input is one step or a batch.
perform(_Ref, Session, #{<<"action">> := <<"screenshot">>}, _Before) ->
    case capture(Session, false, ?SHOT_FILE) of
        {ok, Image} -> #{kind => screenshot, image => Image, uncertain => false, warning => undefined};
        error -> ?ERR(502, ?SHOT_FAILED)
    end;
perform(_Ref, Session, #{<<"action">> := <<"inspect">>}, _Before) ->
    inspect(Session);
perform(_Ref, Session, #{<<"action">> := <<"zoom">>, <<"region">> := Region}, _Before) ->
    zoom(Session, Region);
perform(Ref, Session, #{<<"actions">> := Steps}, Before) ->
    steps(Ref, Session, Steps, Before);
perform(Ref, Session, Action, Before) ->
    steps(Ref, Session, [Action], Before).

steps(Ref, Session, Steps, Before) ->
    N = length(Steps),
    {Uncertain, Warning} = run_steps(Ref, Session, lists:zip(lists:seq(1, N), Steps), N, Before, false),
    case capture(Session, true, ?SHOT_FILE) of
        {ok, Image} ->
            #{kind => input, image => Image, uncertain => Uncertain, warning => Warning};
        error ->
            #{kind => input, image => <<>>, uncertain => Uncertain,
              warning => case Warning of
                             undefined -> ?NO_SHOT;
                             _ -> Warning
                         end}
    end.

run_steps(_Ref, _Session, [], _N, _Before, _Sent) ->
    {false, undefined};
run_steps(Ref, Session, [{I, Step} | Rest], N, Before, Sent) ->
    case resolve(Ref, Session, Step) of
        {error, Msg} when not Sent ->
            ?ERR(409, Msg);
        {error, Msg} ->
            {false, <<(step_label(I, N, Step))/binary, " was not sent: ", Msg/binary,
                      " It and the steps after it were not sent; take a screenshot.">>};
        {ok, Resolved} ->
            _ = case Sent of
                    false -> Before();
                    true -> ok
                end,
            %% xdotool dispatches sequentially: a later failure can follow a
            %% delivered click or Return, and a lost client cannot tell
            %% whether input occurred. Never replay it here.
            case muse_computer_docker:desktop(Session, input_script(), input_argv(Resolved)) of
                #{exit_code := 0, timed_out := false, interrupted := false} when Rest =:= [] ->
                    {false, undefined};
                #{exit_code := 0, timed_out := false, interrupted := false} ->
                    _ = (catch muse_computer_docker:desktop(Session, settle_script(?STEP_PROBES), [])),
                    run_steps(Ref, Session, Rest, N, Before, true);
                _ when N =:= 1 ->
                    {true, ?UNCERTAIN};
                _ ->
                    {true, <<(step_label(I, N, Step))/binary, ": ", ?UNCERTAIN/binary,
                             " The steps after it were not sent.">>}
            end
    end.

step_label(I, N, Step) ->
    <<"Step ", (integer_to_binary(I))/binary, " of ", (integer_to_binary(N))/binary,
      " (", (describe_step(Step))/binary, ")">>.

%% M14: an `element` becomes the centre of the element as it is now, after
%% a11y.py re-reads it and its role and name still match the inspect.
resolve(Ref, Session, Step = #{<<"element">> := N}) ->
    Label = <<"#", (integer_to_binary(N))/binary>>,
    case inspected(Ref, N) of
        undefined ->
            {error, <<"There is no element ", Label/binary, ": run inspect first">>};
        #{<<"path">> := Path, <<"role">> := Role, <<"name">> := Name} ->
            case a11y(Session, [<<"verify">>, muse_json:encode(Path)]) of
                {ok, #{<<"ok">> := true, <<"role">> := Role, <<"name">> := Name,
                       <<"x">> := X, <<"y">> := Y, <<"w">> := W, <<"h">> := H}} ->
                    {ok, Step#{<<"coordinate">> => [clamp(X + W div 2, ?WIDTH), clamp(Y + H div 2, ?HEIGHT)]}};
                {ok, _} ->
                    {error, <<"Element ", Label/binary, " (", Role/binary, " ", (muse_json:encode(Name))/binary,
                              ") has changed or is no longer shown: run inspect again">>};
                error ->
                    {error, <<"Element ", Label/binary, " could not be checked: run inspect again">>}
            end
    end;
resolve(_Ref, _Session, Step) ->
    {ok, Step}.

clamp(V, Max) -> max(0, min(Max - 1, V)).

inspected(Ref, N) ->
    case muse_store:get(muse_computer:owner(Ref), ?ELEMENTS, latest_id(Ref)) of
        #{<<"elements">> := Els} -> case [E || E = #{<<"n">> := M} <- Els, M =:= N] of
                                        [E | _] -> E;
                                        [] -> undefined
                                    end;
        _ -> undefined
    end.

inspect(Session) ->
    case a11y(Session, [<<"list">>]) of
        {ok, #{<<"elements">> := Els} = Out} when is_list(Els) ->
            Numbered = [E#{<<"n">> => I} || {I, E} <- lists:zip(lists:seq(1, length(Els)), Els), is_map(E)],
            #{kind => inspect, image => <<>>, uncertain => false, elements => Numbered,
              warning => case Out of
                             #{<<"truncated">> := true} ->
                                 <<"Only the first elements are listed; use the screenshot for the rest.">>;
                             _ -> undefined
                         end};
        _ ->
            ?ERR(502, <<"The desktop's accessibility tree could not be read; use a screenshot">>)
    end.

a11y(Session, Args) ->
    try muse_computer_docker:desktop(Session, a11y_script(), Args) of
        #{exit_code := 0, timed_out := false, interrupted := false, truncated := false, stdout := Out} ->
            case muse_json:decode(Out) of
                {ok, M} when is_map(M) -> {ok, M};
                _ -> error
            end;
        _ ->
            error
    catch
        _:_ -> error
    end.

zoom(Session, Region) ->
    Result = try muse_computer_docker:desktop(Session, zoom_script(Region, ?ZOOM_FILE), []) of
                 #{exit_code := 0, timed_out := false, interrupted := false, truncated := false,
                   stdout := Out} ->
                     [Size, B64] = binary:split(string:trim(Out), <<"\n">>),
                     [_, F] = binary:split(Size, <<" ">>),
                     <<16#FF, 16#D8, 16#FF, _/binary>> = Image = base64:decode(B64),
                     {Image, binary_to_integer(F)};
                 _ ->
                     error
             catch
                 _:_ -> error
             end,
    case Result of
        {Img, Factor} ->
            #{kind => zoom, image => Img, uncertain => false, warning => undefined,
              zoom => #{<<"region">> => Region, <<"factor">> => Factor}};
        error ->
            ?ERR(502, ?SHOT_FAILED)
    end.

%% @doc The inspect list for the model, one element per line:
%% `#3 push button "OK" at (640, 412) 80x24 [focused] = "text"`; `at` is the
%% centre, which `element` clicks.
-spec format_elements([map()]) -> binary().
format_elements(Els) ->
    iolist_to_binary(lists:join(<<"\n">>, [format_element(E) || E <- Els])).

format_element(E = #{<<"n">> := N, <<"role">> := Role, <<"x">> := X, <<"y">> := Y,
                     <<"w">> := W, <<"h">> := H}) ->
    Name = maps:get(<<"name">>, E, <<>>),
    [<<"#">>, integer_to_binary(N), <<" ">>, Role,
     [[<<" ">>, muse_json:encode(Name)] || Name =/= <<>>],
     <<" at (">>, integer_to_binary(clamp(X + W div 2, ?WIDTH)), <<", ">>,
     integer_to_binary(clamp(Y + H div 2, ?HEIGHT)), <<") ">>,
     integer_to_binary(W), <<"x">>, integer_to_binary(H),
     case maps:get(<<"states">>, E, []) of
         [] -> [];
         States -> [<<" [">>, lists:join(<<", ">>, States), <<"]">>]
     end,
     case E of
         #{<<"text">> := T} -> [<<" = ">>, muse_json:encode(T)];
         _ -> []
     end];
format_element(_) ->
    [].

same_as_latest(Ref, Image) ->
    case muse_store:get(muse_computer:owner(Ref), ?SCREENS, latest_id(Ref)) of
        #{<<"sha256">> := Sha, <<"receiptId">> := Previous} ->
            case muse_ids:sha256hex(Image) of
                Sha -> Previous;
                _ -> undefined
            end;
        _ ->
            undefined
    end.

store_elements(Ref, ReceiptId, Els, At) ->
    Keep = [maps:with([<<"n">>, <<"path">>, <<"role">>, <<"name">>], E) || E <- Els],
    _ = muse_store:put(muse_computer:owner(Ref), ?ELEMENTS, #{<<"id">> => latest_id(Ref),
                                                              <<"receiptId">> => ReceiptId,
                                                              <<"elements">> => Keep,
                                                              <<"inspectedAt">> => At}),
    ok.

capture(Session, AfterInput, File) ->
    try muse_computer_docker:desktop(Session, shot_script(AfterInput, File), []) of
        #{exit_code := 0, timed_out := false, interrupted := false, truncated := false,
          stdout := Out} ->
            try base64:decode(string:trim(Out)) of
                <<16#FF, 16#D8, 16#FF, _/binary>> = Image -> {ok, Image};
                _ -> error
            catch
                _:_ -> error
            end;
        _ ->
            error
    catch
        _:_ -> error
    end.

store_screenshot(Ref, ReceiptId, Image, TakenAt) ->
    Dir = screens_dir(),
    ok = filelib:ensure_path(Dir),
    ok = file:change_mode(Dir, 8#700),
    Blob = blob(Ref),
    Temporary = filename:join(Dir, <<ReceiptId/binary, ".tmp">>),
    try
        {ok, Fd} = file:open(Temporary, [write, exclusive, binary, raw]),
        try
            ok = file:change_mode(Temporary, 8#600),
            ok = file:write(Fd, Image)
        after
            ok = file:close(Fd)
        end,
        ok = file:rename(Temporary, filename:join(Dir, Blob))
    after
        _ = file:delete(Temporary)
    end,
    _ = muse_store:put(muse_computer:owner(Ref), ?SCREENS, #{<<"id">> => latest_id(Ref),
                                          <<"receiptId">> => ReceiptId,
                                          <<"mimeType">> => ?MIME,
                                          <<"blob">> => Blob,
                                          <<"sha256">> => muse_ids:sha256hex(Image),
                                          <<"takenAt">> => TakenAt}),
    ok.

screenshot(Ref, ReceiptId) ->
    Shot = muse_store:get(muse_computer:owner(Ref), ?SCREENS, latest_id(Ref)),
    Stale = Shot =:= undefined
        orelse (ReceiptId =/= undefined andalso maps:get(<<"receiptId">>, Shot, undefined) =/= ReceiptId),
    Stale andalso ?ERR(404, <<"No desktop screenshot yet">>),
    Blob = blob(Ref),
    Bytes = case maps:get(<<"blob">>, Shot, undefined) of
                Blob ->
                    case file:read_file(filename:join(screens_dir(), Blob)) of
                        {ok, B} -> B;
                        {error, _} -> ?ERR(404, <<"No desktop screenshot yet">>)
                    end;
                _ ->
                    ?ERR(404, <<"No desktop screenshot yet">>)
            end,
    #{mime_type => maps:get(<<"mimeType">>, Shot, ?MIME), bytes => Bytes}.

blob(Ref) ->
    Hash = muse_ids:sha256hex(muse_computer:owner(Ref)),
    case muse_computer:is_legacy(Ref) of
        true -> <<Hash/binary, ".jpg">>;
        false -> <<Hash/binary, "-", (muse_computer:computer_id(Ref))/binary, ".jpg">>
    end.

screens_dir() ->
    filename:join(muse_config:get(data_dir), "desktop-screens").
