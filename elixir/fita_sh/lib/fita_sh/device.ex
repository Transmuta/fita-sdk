defmodule FitaSh.Device do
  @moduledoc """
  The device in a `User-Agent`, as Fita reads it (`contract/devices.json`): the words Analytics shows and a flag
  rule by device compares with. The order matters: an iPad says "Mac OS X", and Android says "Linux".
  """

  # what is past this is junk or an attack
  @max 512
  @bots ~w(bot crawl spider slurp headless curl/ wget/ python-requests go-http-client httpclient java/ lighthouse
           pingdom uptime facebookexternalhit)
  @desktops ["Windows", "CrOS", "Macintosh", "Mac OS X", "Linux", "X11"]

  @doc "The device, or `nil` when the `User-Agent` says nothing."
  @spec of(term()) :: String.t() | nil
  def of(agent) when is_binary(agent) and agent != "" do
    agent = binary_part(agent, 0, min(byte_size(agent), @max))
    if agent |> String.downcase(:ascii) |> String.contains?(@bots), do: "bot", else: person(agent)
  end

  def of(_none), do: nil

  defp person(agent) do
    mobile? = String.contains?(agent, "Mobile")

    cond do
      String.contains?(agent, "iPad") -> "tablet"
      String.contains?(agent, ["iPhone", "iPod"]) -> "mobile"
      String.contains?(agent, "Android") -> if mobile?, do: "mobile", else: "tablet"
      String.contains?(agent, @desktops) -> "desktop"
      mobile? -> "mobile"
      true -> "other"
    end
  end
end
