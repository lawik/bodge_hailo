defmodule BodgeHailo.API.NetworkGroup do
  @moduledoc """
  Represents a configured network group on a VDevice.
  """
  defstruct ref: nil,
            vdevice_ref: nil,
            # Placeholder, might need to get from NIF if available
            name: nil,
            input_vstream_infos: [],
            output_vstream_infos: []

  @type t :: %__MODULE__{
          ref: reference() | nil,
          vdevice_ref: reference() | nil,
          name: String.t() | nil,
          input_vstream_infos: [BodgeHailo.API.VStreamInfo.t()],
          output_vstream_infos: [BodgeHailo.API.VStreamInfo.t()]
        }
end
