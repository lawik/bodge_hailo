defmodule BodgeHailo.API.VDevice do
  @moduledoc """
  Represents a Hailo Virtual Device.
  """
  defstruct ref: nil

  @type t :: %__MODULE__{ref: reference() | nil}
end
