defmodule Clay.TestHygiene do
  @moduledoc "Pure source checks for test isolation, external-tool classification and bounded writer syncs."
  @integration_tags ~w(integration openscad clay_py codex minio codex_worker_container hosted_worker_container clay_local_compose)a

  @reasons Map.new(~w(shared tool-stub sleep-ok), &{&1, Regex.compile!("#\\s*#{&1}:\\s*\\S")})

  def violations(source) when is_binary(source),
    do: source |> Code.string_to_quoted_with_comments!() |> violations()

  def violations({ast, comments}) do
    comments = Map.new(comments, &{&1.line, &1.text})

    {_ast, errors} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_, [do: body]]} = node, errors ->
          {node, errors ++ module_errors(body, comments)}

        node, errors ->
          {node, errors}
      end)

    errors ++ sleep_errors(ast, comments) ++ sync_errors(ast)
  end

  defp module_errors(body, comments) do
    nodes =
      case body do
        {:__block__, _, nodes} -> nodes
        node -> [node]
      end

    cases =
      for {:use, meta, [{:__aliases__, _, parts} | options]} <- nodes,
          String.ends_with?(Atom.to_string(List.last(parts)), "Case"),
          opts = List.first(options) || [],
          is_list(opts),
          do: {meta[:line], Keyword.get(opts, :async, parts == [:Clay, :Gates, :Case])}

    integration? = integration?(body)

    Enum.flat_map(cases, fn {line, async?} ->
      serial =
        if async? == false and not reason?(comments, line, "shared"),
          do: [
            {line, "async: false needs # shared: <resource and why> on this or the previous line"}
          ],
          else: []

      serial ++
        calls(body, fn
          {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, _}
          when async? == true and fun in [:put_env, :delete_env] ->
            {meta[:line], "async: true must inject dependencies instead of Application.#{fun}"}

          {{:., _, [{:__aliases__, _, [:System]}, fun]}, meta, args}
          when fun in [:find_executable, :cmd] ->
            if external_tool?(args) and not integration? and
                 not reason?(comments, meta[:line], "tool-stub") do
              {meta[:line],
               "real external tools need :integration; stubbed calls need # tool-stub: <reason>"}
            end

          _ ->
            nil
        end)
    end)
  end

  defp sleep_errors(ast, comments) do
    calls(ast, fn
      {{:., _, [{:__aliases__, _, [:Process]}, :sleep]}, meta, _} ->
        unless reason?(comments, meta[:line], "sleep-ok"),
          do:
            {meta[:line], "Process.sleep needs # sleep-ok: <reason> on this or the previous line"}

      {{:., _, [:timer, :sleep]}, meta, _} ->
        {meta[:line], ":timer.sleep is forbidden in test/"}

      _ ->
        nil
    end)
  end

  # A hung writer should fail at the 5 s default, not stall to the ExUnit timeout.
  defp sync_errors(ast) do
    calls(ast, fn
      {{:., _, [{:__aliases__, _, parts}, :sync]}, meta, args} ->
        if List.last(parts) == :ReelWriter and :infinity in args,
          do: {meta[:line], "ReelWriter.sync must keep its 5 s default, not :infinity"}

      _ ->
        nil
    end)
  end

  defp calls(ast, check) do
    {_, errors} =
      Macro.prewalk(ast, [], fn node, errors ->
        case check.(node) do
          nil -> {node, errors}
          error -> {node, [error | errors]}
        end
      end)

    Enum.reverse(errors)
  end

  defp integration?(body) do
    calls(body, fn
      {:@, _, [{tag, _, [value]}]} when tag in [:tag, :moduletag, :describetag] ->
        if (is_atom(value) and value in @integration_tags) or
             (is_list(value) and Enum.any?(@integration_tags, &Keyword.get(value, &1, false))),
           do: true

      _ ->
        nil
    end) != []
  end

  defp external_tool?(args) do
    # Include variable commands (python, uv, docker) and Application's OpenSCAD setting.
    command = Macro.to_string(args)
    Regex.match?(~r/(?:openscad|python|clay[_-]py|\buv\b|\bnode\b|docker|bambu)/i, command)
  end

  defp reason?(comments, line, marker) do
    Enum.any?([line - 1, line], fn number ->
      Regex.match?(Map.fetch!(@reasons, marker), Map.get(comments, number, ""))
    end)
  end
end
