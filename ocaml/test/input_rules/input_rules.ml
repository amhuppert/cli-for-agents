open Cli_for_agents

let pattern = Input.pattern ~description:"Pattern"

let () =
  List.iter
    (fun source ->
      match pattern source with
      | exception Contract_error _ -> ()
      | _ -> failwith ("Unsupported pattern accepted: " ^ source))
    [
      "[^]";
      "[a-zA-Zz-a]";
      "(?=ab)";
      "[z-a]";
      "a{300}";
      "a{3,2}";
      "x++";
      {|\p{L}|};
      {|[\w]|};
      "(a|b)";
      "^x$y";
      {|\1|};
      "é";
    ]

let accepts source value =
  let field = Input.flag "code" "Code." (pattern source) in
  match Input.default value field with exception Contract_error _ -> false | _ -> true

let () =
  List.iter
    (fun (source, yes, no) ->
      List.iter
        (fun s -> if not (accepts source s) then failwith (source ^ " rejected " ^ s))
        yes;
      List.iter
        (fun s -> if accepts source s then failwith (source ^ " accepted " ^ s))
        no)
    [
      ({|[A-Z]{2}\d+|}, [ "inside AB1 here"; "XY42" ], [ "Ab1"; "ABC" ]);
      ("^x{1,255}y$", [ "xy"; String.make 255 'x' ^ "y" ], [ String.make 40 'x' ^ "z" ]);
      ("^.$", [ "🌍"; "β"; " " ], [ ""; "a\n"; "\u{2028}"; "\r"; "\n" ]);
      ({|^\w{1,3}\s\S+$|}, [ "a ok"; "b_0\u{3000}🫖" ], [ " "; "a  b"; "aaaa b" ]);
      ({|^\(a\|b\)\.$|}, [ "(a|b)." ], [ "a."; "b." ]);
      ("^[-a-z][^A-Z]{2,}$", [ "-🌍!"; "a-jkl" ], [ "ab"; "aBc" ]);
    ]
