defmodule FitaSh.DriverError do
  @moduledoc "An error with the fields a driver would put on it, the row's values included."
  defexception ~w(message cause code errno port address constraint table status detail sql query config)a
end

defmodule FitaSh.GroupError do
  @moduledoc "An error that gathers others."
  defexception [:message, :errors]
end
