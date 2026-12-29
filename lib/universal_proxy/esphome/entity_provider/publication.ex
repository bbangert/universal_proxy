defmodule UniversalProxy.ESPHome.EntityProvider.Publication do
  @moduledoc "One writer for the complete ESPHome device list and connection refresh."
  require Logger
  alias UniversalProxy.USB.{Entities, Inventory}

  def all_devices(t), do: t.desired.devices ++ t.usb.devices

  def snapshot do
    case Inventory.snapshot() do
      {:ok, state} ->
        Entities.build(state)

      :unknown ->
        :unknown
    end
  catch
    :exit, _ -> :unknown
  end

  def boot_devices do
    case snapshot() do
      :unknown -> []
      usb -> usb.devices
    end
  end

  def refresh(%{usb_source: nil} = t, _), do: t

  def refresh(t, apply?) do
    case t.usb_source.() do
      :unknown ->
        %{t | usb_known: false}

      usb ->
        changed? = not t.usb_known or usb.devices != t.usb.devices or usb.ads != t.usb.ads
        next = %{t | usb: usb, usb_known: true}

        cond do
          not apply? ->
            next

          changed? ->
            changed(next)

          true ->
            for response <- usb.states -- t.usb.states, do: t.push.(t.server, response)
            next
        end
    end
  end

  def changed(t), do: apply_pending(%{t | version: t.version + 1, pending: :update})
  def apply_pending(%{usb_known: false} = t), do: t

  # ── Apply ────────────────────────────────────────────────────────────

  # Only a build that was read (or the last good one) is ever pushed: an
  # unknown one is a placeholder, and pushing it would make HA delete the
  # mesh Espex still holds.
  def apply_pending(%{source: :none} = t), do: t
  def apply_pending(%{pending: nil} = t), do: t

  def apply_pending(%{pending: :update} = t) do
    Logger.info("EntityProvider: composite entities changed; updating Home Assistant")

    case espex(fn -> t.update_device_config.(t.server, devices: all_devices(t)) end) do
      :ok ->
        apply_pending(%{t | pending: :reconnect})

      error ->
        Logger.debug(
          "EntityProvider: mesh sub-device update failed (#{inspect(error)}); retrying"
        )

        retry_apply(t)
    end
  end

  def apply_pending(%{pending: :reconnect} = t) do
    case espex(fn -> t.disconnect_clients.(t.server) end) do
      :ok ->
        %{t | pending: nil, apply_timer: nil, apply_backoff_ms: t.retry_ms}

      error ->
        Logger.debug(
          "EntityProvider: Home Assistant reconnect failed (#{inspect(error)}); retrying"
        )

        retry_apply(t)
    end
  end

  defp retry_apply(%{apply_timer: token} = t) when is_reference(token), do: t

  defp retry_apply(t) do
    token = make_ref()
    Process.send_after(self(), {:mesh_apply, token}, t.apply_backoff_ms)
    %{t | apply_timer: token, apply_backoff_ms: min(30_000, t.apply_backoff_ms * 2)}
  end

  # Unknown: nothing to compare Espex with; only the read is retried.

  # An Espex that started on other sub-devices than `desired`.
  def verify_applied(%{pending: nil} = t) do
    expected = all_devices(t)

    case espex(fn -> t.espex_devices.(t.server) end) do
      devices when is_list(devices) and devices != expected ->
        Logger.info("EntityProvider: Espex holds other composite sub-devices; updating")
        apply_pending(%{t | pending: :update})

      _same_or_down ->
        t
    end
  end

  def verify_applied(t), do: t

  # Espex down or restarting: a call exits, its registry raises.
  defp espex(fun) do
    fun.()
  rescue
    ArgumentError -> {:error, :not_running}
  catch
    :exit, _reason -> {:error, :not_running}
  end
end
