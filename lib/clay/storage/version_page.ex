defmodule Clay.Storage.VersionPage do
  @moduledoc false

  def parse(xml) when is_binary(xml) do
    if String.contains?(xml, "<!"), do: throw(:invalid_xml)
    {document, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    [_] = :xmerl_xpath.string(~c"/ListVersionsResult", document)

    versions =
      for node <-
            :xmerl_xpath.string(
              ~c"/ListVersionsResult/Version | /ListVersionsResult/DeleteMarker",
              document
            ) do
        key = text(node, ~c"Key/text()") |> URI.decode()
        version = text(node, ~c"VersionId/text()")
        if key == "" or version == "", do: throw(:invalid_xml)
        {key, version}
      end

    next =
      case text(document, ~c"/ListVersionsResult/IsTruncated/text()") do
        "false" ->
          nil

        "true" ->
          key = text(document, ~c"/ListVersionsResult/NextKeyMarker/text()") |> URI.decode()
          version = text(document, ~c"/ListVersionsResult/NextVersionIdMarker/text()")
          if key == "" or version == "", do: throw(:invalid_xml)
          [{"key-marker", key}, {"version-id-marker", version}]

        _ ->
          throw(:invalid_xml)
      end

    {:ok, %{versions: versions, next: next}}
  rescue
    _ -> {:error, :invalid_version_page}
  catch
    _, _ -> {:error, :invalid_version_page}
  end

  defp text(node, xpath) do
    :xmerl_xpath.string(xpath, node)
    |> Enum.map(fn text -> elem(text, 4) end)
    |> IO.iodata_to_binary()
  end
end
