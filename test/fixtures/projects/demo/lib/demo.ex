defmodule Demo do
  @type id :: integer()

  @spec double(integer()) :: integer()
  def double(x), do: x * 2

  @spec next(id()) :: id()
  def next(x), do: x + 1

  # Breaks its contract: returns :error, not :ok.
  @spec ok(atom()) :: :ok
  def ok(_), do: :error

  @spec label(atom()) :: String.t()
  def label(a), do: Atom.to_string(a)

  # Calls into an unresolved type, so the body's return type is dynamic():
  # the contract cannot be checked.
  @spec run(Remote.t()) :: :ok
  def run(server), do: server.run()
end
