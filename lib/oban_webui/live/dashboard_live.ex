defmodule ObanWebUI.Live.DashboardLive do
  @moduledoc false

  use Phoenix.LiveView

  alias ObanWebUI.Filters
  alias ObanWebUI.Jobs

  @runtime_intervals [2_000, 5_000, 10_000, 30_000, 60_000]
  @runtime_metrics [
    %{key: :available, label: "available", color: "#0284c7"},
    %{key: :executing, label: "executing", color: "#0f766e"},
    %{key: :retryable, label: "retryable", color: "#d97706"},
    %{key: :completed, label: "completed", color: "#334155"}
  ]

  @impl true
  def mount(_params, session, socket) do
    oban_ui_session = Map.get(session, "oban_ui", %{})
    oban_name = resolve_oban_name!(Map.get(oban_ui_session, "oban_name", Oban))
    page_size = parse_positive_integer(Map.get(oban_ui_session, "page_size"), 25)

    {:ok,
     socket
     |> assign(:page_title, "Oban UI")
     |> assign(:oban_name, oban_name)
     |> assign(:page_size, page_size)
     |> assign(:current_path, "")
     |> assign(:filters, Filters.from_params(%{}, page_size))
     |> assign(:jobs, [])
     |> assign(:state_counts, %{})
     |> assign(:queues, [])
     |> assign(:workers, [])
     |> assign(:total_jobs, 0)
     |> assign(:total_pages, 1)
     |> assign(:selected_job, nil)
     |> assign(:show_args_help, false)
     |> assign(:selected_job_ids, MapSet.new())
     |> assign(:show_runtime_activity, false)
     |> assign(:runtime_refresh_ms, 5_000)
     |> assign(:runtime_interval_options, runtime_interval_options())
     |> assign(:runtime_points_limit, 72)
     |> assign(:runtime_series, [])
     |> assign(:runtime_chart, runtime_chart([]))
     |> assign(:runtime_timer_ref, nil)
     |> maybe_schedule_runtime_tick()}
  end

  @impl true
  def handle_params(params, uri, socket) do
    filters = Filters.from_params(params, socket.assigns.page_size)
    current_path = uri |> URI.parse() |> Map.get(:path, "")

    {:noreply,
     socket
     |> assign(:filters, filters)
     |> assign(:current_path, current_path)
     |> refresh_dashboard(filters)
     |> assign(:selected_job, nil)
     |> assign(:show_args_help, false)
     |> assign(:selected_job_ids, MapSet.new())}
  end

  @impl true
  def handle_event("filter", params, socket) do
    new_filters =
      params
      |> Map.take(["state", "queue", "worker", "search"])
      |> Map.put("page", "1")
      |> Map.put("page_size", Integer.to_string(socket.assigns.page_size))

    {:noreply, push_patch(socket, to: build_path(socket.assigns.current_path, new_filters))}
  end

  def handle_event("paginate", %{"page" => page}, socket) do
    page = parse_positive_integer(page, socket.assigns.filters.page)
    params = socket.assigns.filters |> Map.put(:page, page) |> Filters.to_params()

    {:noreply, push_patch(socket, to: build_path(socket.assigns.current_path, params))}
  end

  def handle_event("job_action", %{"job_id" => raw_job_id, "action" => action}, socket) do
    case parse_positive_integer(raw_job_id, 0) do
      0 ->
        {:noreply, put_flash(socket, :error, "Invalid job id")}

      job_id ->
        case Jobs.get_job(socket.assigns.oban_name, job_id) do
          nil ->
            {:noreply, put_flash(socket, :error, "Job #{job_id} not found")}

          job ->
            if Jobs.job_action_allowed?(job, action) do
              case Jobs.perform_job_action(socket.assigns.oban_name, job_id, action) do
                :ok ->
                  {:noreply, socket |> put_flash(:info, "Job action completed") |> refresh()}

                {:error, reason} ->
                  {:noreply, put_flash(socket, :error, "Job action failed: #{inspect(reason)}")}

                other ->
                  {:noreply, put_flash(socket, :error, "Job action failed: #{inspect(other)}")}
              end
            else
              {:noreply,
               put_flash(
                 socket,
                 :error,
                 "Action #{action} is not available for #{job.state} job"
               )}
            end
        end
    end
  end

  def handle_event("queue_action", %{"queue" => queue, "action" => action}, socket) do
    case Jobs.perform_queue_action(socket.assigns.oban_name, queue, action) do
      :ok ->
        {:noreply, socket |> put_flash(:info, "Queue action completed") |> refresh()}

      {:error, :queue_not_configured} ->
        {:noreply, put_flash(socket, :error, "Queue #{queue} is not configured in this node")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Queue action failed: #{inspect(reason)}")}

      other ->
        {:noreply, put_flash(socket, :error, "Queue action failed: #{inspect(other)}")}
    end
  end

  def handle_event("open_job_details", %{"job_id" => raw_job_id}, socket) do
    case parse_positive_integer(raw_job_id, 0) do
      0 ->
        {:noreply, put_flash(socket, :error, "Invalid job id")}

      job_id ->
        case Jobs.get_job(socket.assigns.oban_name, job_id) do
          nil ->
            {:noreply, put_flash(socket, :error, "Job #{job_id} not found")}

          job ->
            {:noreply, assign(socket, :selected_job, job)}
        end
    end
  end

  def handle_event("close_job_details", _params, socket) do
    {:noreply, assign(socket, :selected_job, nil)}
  end

  def handle_event("open_args_help", _params, socket) do
    {:noreply, assign(socket, :show_args_help, true)}
  end

  def handle_event("close_args_help", _params, socket) do
    {:noreply, assign(socket, :show_args_help, false)}
  end

  def handle_event("set_runtime_interval", %{"interval" => raw_interval}, socket) do
    interval = parse_runtime_interval(raw_interval, socket.assigns.runtime_refresh_ms)

    {:noreply,
     socket
     |> assign(:runtime_refresh_ms, interval)
     |> maybe_schedule_runtime_tick()}
  end

  def handle_event("toggle_runtime_activity", _params, socket) do
    show_runtime_activity = !socket.assigns.show_runtime_activity

    {:noreply,
     socket
     |> assign(:show_runtime_activity, show_runtime_activity)
     |> maybe_seed_runtime_snapshot()
     |> maybe_schedule_runtime_tick()}
  end

  def handle_event("toggle_job_select", %{"job_id" => raw_job_id}, socket) do
    case parse_positive_integer(raw_job_id, 0) do
      0 ->
        {:noreply, put_flash(socket, :error, "Invalid job id")}

      job_id ->
        selected =
          if MapSet.member?(socket.assigns.selected_job_ids, job_id) do
            MapSet.delete(socket.assigns.selected_job_ids, job_id)
          else
            MapSet.put(socket.assigns.selected_job_ids, job_id)
          end

        {:noreply, assign(socket, :selected_job_ids, selected)}
    end
  end

  def handle_event("select_page_jobs", _params, socket) do
    selected =
      socket.assigns.jobs
      |> Enum.map(& &1.id)
      |> MapSet.new()

    {:noreply, assign(socket, :selected_job_ids, selected)}
  end

  def handle_event("clear_job_selection", _params, socket) do
    {:noreply, assign(socket, :selected_job_ids, MapSet.new())}
  end

  def handle_event("bulk_job_action", %{"action" => action}, socket) do
    job_ids = MapSet.to_list(socket.assigns.selected_job_ids)
    allowed_actions = ~w(retry cancel delete)

    if action not in allowed_actions do
      {:noreply, put_flash(socket, :error, "Unsupported bulk action #{inspect(action)}")}
    else
      :ok
    end
    |> case do
      {:noreply, _} = response ->
        response

      :ok when job_ids == [] ->
        {:noreply, put_flash(socket, :error, "Select jobs first")}

      :ok ->
        jobs_by_id =
          socket.assigns.oban_name
          |> Jobs.get_jobs(job_ids)
          |> Map.new(&{&1.id, &1})

        {ok_count, skipped_count, missing_count, fail_count} =
          Enum.reduce(job_ids, {0, 0, 0, 0}, fn job_id,
                                                {ok_acc, skipped_acc, missing_acc, fail_acc} ->
            case Map.get(jobs_by_id, job_id) do
              nil ->
                {ok_acc, skipped_acc, missing_acc + 1, fail_acc}

              job ->
                if Jobs.job_action_allowed?(job, action) do
                  case Jobs.perform_job_action(socket.assigns.oban_name, job_id, action) do
                    :ok -> {ok_acc + 1, skipped_acc, missing_acc, fail_acc}
                    _ -> {ok_acc, skipped_acc, missing_acc, fail_acc + 1}
                  end
                else
                  {ok_acc, skipped_acc + 1, missing_acc, fail_acc}
                end
            end
          end)

        message_parts =
          ["Bulk #{action}: #{ok_count} ok"]
          |> maybe_add_bulk_stat(skipped_count, "skipped")
          |> maybe_add_bulk_stat(missing_count, "missing")
          |> maybe_add_bulk_stat(fail_count, "failed")

        level =
          if fail_count > 0 or missing_count > 0 do
            :error
          else
            :info
          end

        {:noreply,
         socket
         |> put_flash(level, Enum.join(message_parts, ", "))
         |> assign(:selected_job_ids, MapSet.new())
         |> refresh()}
    end
  end

  def handle_event("queue_bulk_action", %{"action" => action}, socket) do
    case Jobs.perform_all_queues_action(socket.assigns.oban_name, action) do
      :ok ->
        {:noreply, socket |> put_flash(:info, "Queue bulk action completed") |> refresh()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Queue bulk action failed: #{inspect(reason)}")}

      other ->
        {:noreply, put_flash(socket, :error, "Queue bulk action failed: #{inspect(other)}")}
    end
  end

  @impl true
  def handle_info(:runtime_tick, socket) do
    if socket.assigns.show_runtime_activity do
      {:noreply,
       socket
       |> refresh_dashboard(socket.assigns.filters)
       |> maybe_schedule_runtime_tick()}
    else
      {:noreply, assign(socket, :runtime_timer_ref, nil)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class={["oban-ui-shell", overlay_open?(@selected_job, @show_args_help) && "oban-ui-shell--overlay-open"]}>
      <style>
        .oban-ui-shell {
          --oban-bg-top: #f4fbff;
          --oban-bg-bottom: #dce8ff;
          --oban-stroke: #dbe7f7;
          --oban-panel: rgba(255, 255, 255, 0.86);
          --oban-panel-strong: rgba(255, 255, 255, 0.95);
          --oban-text: #10213d;
          --oban-muted: #516382;
          --oban-accent: #0f766e;
          --oban-accent-soft: #e2f6f2;
          --oban-warn: #b45309;
          --oban-good: #166534;
          --oban-danger: #9f1239;
          --oban-shadow: 0 22px 45px -28px rgba(16, 33, 61, 0.65);
          position: relative;
          min-height: 100dvh;
          padding: 1.4rem 1rem 2.5rem;
          font-family: "Avenir Next", "Trebuchet MS", "Segoe UI", sans-serif;
          color: var(--oban-text);
          background-color: var(--oban-bg-bottom);
          background:
            radial-gradient(circle at 12% 12%, rgba(20, 184, 166, 0.22), transparent 32%),
            radial-gradient(circle at 94% 2%, rgba(249, 115, 22, 0.2), transparent 26%),
            linear-gradient(155deg, var(--oban-bg-top), var(--oban-bg-bottom));
        }

        .oban-ui-shell--overlay-open {
          height: 100dvh;
          overflow: hidden;
        }

        .oban-ui-shell::before {
          content: "";
          position: absolute;
          inset: 0;
          background-image: linear-gradient(rgba(16, 33, 61, 0.03) 1px, transparent 1px),
            linear-gradient(90deg, rgba(16, 33, 61, 0.03) 1px, transparent 1px);
          background-size: 48px 48px;
          pointer-events: none;
        }

        .oban-ui-container {
          position: relative;
          z-index: 1;
          max-width: 1380px;
          margin: 0 auto;
          display: grid;
          gap: 1rem;
        }

        .oban-ui-reveal {
          animation: oban-reveal 420ms both;
        }

        .oban-ui-reveal--2 {
          animation-delay: 90ms;
        }

        .oban-ui-reveal--3 {
          animation-delay: 170ms;
        }

        @keyframes oban-reveal {
          from {
            opacity: 0;
            transform: translateY(14px);
          }

          to {
            opacity: 1;
            transform: translateY(0);
          }
        }

        .oban-ui-hero {
          display: flex;
          justify-content: space-between;
          gap: 1rem;
          align-items: center;
          padding: 1.2rem 1.25rem;
          border-radius: 18px;
          border: 1px solid var(--oban-stroke);
          background: linear-gradient(125deg, rgba(255, 255, 255, 0.97), rgba(237, 248, 255, 0.88));
          box-shadow: var(--oban-shadow);
        }

        .oban-ui-eyebrow {
          margin: 0;
          font-size: 0.72rem;
          text-transform: uppercase;
          letter-spacing: 0.16em;
          color: var(--oban-muted);
          font-weight: 700;
        }

        .oban-ui-title {
          margin: 0.2rem 0 0;
          font-size: 1.55rem;
          line-height: 1.15;
        }

        .oban-ui-subtitle {
          margin: 0.35rem 0 0;
          color: var(--oban-muted);
          font-size: 0.93rem;
        }

        .oban-ui-hero-meta {
          display: flex;
          gap: 0.7rem;
          flex-wrap: wrap;
          justify-content: flex-end;
        }

        .oban-ui-metric-pill {
          border: 1px solid var(--oban-stroke);
          border-radius: 999px;
          background: var(--oban-panel-strong);
          padding: 0.34rem 0.7rem;
          font-size: 0.79rem;
          color: var(--oban-muted);
          white-space: nowrap;
        }

        .oban-ui-metric-pill strong {
          color: var(--oban-text);
          margin-left: 0.35rem;
        }

        .oban-ui-state-grid {
          display: grid;
          gap: 0.65rem;
          grid-template-columns: repeat(auto-fit, minmax(146px, 1fr));
        }

        .oban-ui-state-card {
          width: 100%;
          border-radius: 14px;
          border: 1px solid var(--oban-stroke);
          background: var(--oban-panel);
          box-shadow: 0 8px 16px -12px rgba(16, 33, 61, 0.45);
          padding: 0.72rem;
          text-align: left;
          transition: transform 120ms ease, box-shadow 120ms ease, border-color 120ms ease;
          cursor: pointer;
        }

        .oban-ui-state-card:hover {
          transform: translateY(-1px);
          box-shadow: 0 14px 20px -15px rgba(16, 33, 61, 0.65);
        }

        .oban-ui-state-card--active {
          border-color: rgba(15, 118, 110, 0.5);
          box-shadow: 0 0 0 2px rgba(15, 118, 110, 0.14);
        }

        .oban-ui-state-card__name {
          display: block;
          margin: 0;
          font-size: 0.68rem;
          text-transform: uppercase;
          letter-spacing: 0.1em;
          color: var(--oban-muted);
          font-weight: 700;
        }

        .oban-ui-state-card__value {
          display: block;
          margin-top: 0.28rem;
          font-size: 1.5rem;
          line-height: 1;
          font-weight: 800;
          color: var(--oban-text);
        }

        .oban-ui-runtime-panel {
          border: 1px solid var(--oban-stroke);
          border-radius: 18px;
          padding: 0.9rem 1rem;
          background: var(--oban-panel);
          box-shadow: var(--oban-shadow);
        }

        .oban-ui-runtime-head {
          display: flex;
          justify-content: space-between;
          align-items: flex-start;
          gap: 0.7rem;
          flex-wrap: wrap;
        }

        .oban-ui-runtime-select {
          min-width: 120px;
          border-radius: 10px;
          border: 1px solid #b8c7dd;
          background: #fff;
          color: var(--oban-text);
          padding: 0.36rem 0.56rem;
          font-size: 0.82rem;
        }

        .oban-ui-runtime-chart-wrap {
          margin-top: 0.64rem;
          border: 1px solid #d7e4f4;
          border-radius: 12px;
          background: rgba(255, 255, 255, 0.94);
          padding: 0.4rem 0.36rem 0.2rem;
          overflow-x: auto;
        }

        .oban-ui-runtime-chart {
          width: 100%;
          min-width: 620px;
          height: auto;
          display: block;
        }

        .oban-ui-runtime-grid-line {
          stroke: #dce8f7;
          stroke-width: 1;
        }

        .oban-ui-runtime-grid-label {
          fill: #627799;
          font-size: 11px;
          font-weight: 600;
        }

        .oban-ui-runtime-line {
          fill: none;
          stroke-width: 2.4;
          stroke-linecap: round;
          stroke-linejoin: round;
        }

        .oban-ui-runtime-empty {
          margin: 0.72rem 0 0;
          color: var(--oban-muted);
          font-size: 0.8rem;
        }

        .oban-ui-runtime-footer {
          margin-top: 0.55rem;
          display: flex;
          justify-content: space-between;
          align-items: center;
          gap: 0.7rem;
          flex-wrap: wrap;
        }

        .oban-ui-runtime-legend {
          display: flex;
          gap: 0.55rem;
          flex-wrap: wrap;
        }

        .oban-ui-runtime-legend-item {
          display: inline-flex;
          align-items: center;
          gap: 0.34rem;
          border: 1px solid #d8e4f4;
          border-radius: 999px;
          background: #fff;
          padding: 0.2rem 0.52rem;
          font-size: 0.73rem;
          color: #2e4567;
          font-weight: 700;
        }

        .oban-ui-runtime-dot {
          width: 8px;
          height: 8px;
          border-radius: 50%;
          display: inline-block;
        }

        .oban-ui-runtime-range {
          color: var(--oban-muted);
          font-size: 0.76rem;
          font-weight: 700;
          letter-spacing: 0.03em;
        }

        .oban-ui-main {
          display: grid;
          gap: 1rem;
          align-items: start;
        }

        .oban-ui-stack {
          display: grid;
          gap: 1rem;
          min-height: 0;
        }

        .oban-ui-panel {
          border: 1px solid var(--oban-stroke);
          border-radius: 18px;
          padding: 1rem;
          background: var(--oban-panel);
          backdrop-filter: blur(8px);
          box-shadow: var(--oban-shadow);
        }

        .oban-ui-panel-title {
          margin: 0;
          font-size: 1.02rem;
          font-weight: 700;
        }

        .oban-ui-panel-head {
          display: flex;
          justify-content: space-between;
          align-items: flex-start;
          gap: 0.7rem;
          flex-wrap: wrap;
        }

        .oban-ui-panel-subtitle {
          margin: 0.25rem 0 0;
          color: var(--oban-muted);
          font-size: 0.82rem;
        }

        .oban-ui-panel--queues,
        .oban-ui-panel--jobs {
          min-height: 0;
        }

        .oban-ui-flash {
          margin-bottom: 0.9rem;
          border-radius: 12px;
          border: 1px solid transparent;
          padding: 0.62rem 0.8rem;
          font-size: 0.82rem;
        }

        .oban-ui-flash--info {
          background: #e8f7ef;
          border-color: #a7e0bf;
          color: #166534;
        }

        .oban-ui-flash--error {
          background: #ffedf0;
          border-color: #f7bec8;
          color: #9f1239;
        }

        .oban-ui-form-grid {
          margin-top: 0.8rem;
          display: grid;
          gap: 0.65rem;
          grid-template-columns: repeat(2, minmax(0, 1fr));
        }

        .oban-ui-field {
          display: flex;
          flex-direction: column;
          gap: 0.26rem;
        }

        .oban-ui-field-label {
          font-size: 0.74rem;
          text-transform: uppercase;
          letter-spacing: 0.07em;
          color: var(--oban-muted);
          font-weight: 700;
        }

        .oban-ui-input {
          width: 100%;
          border-radius: 10px;
          border: 1px solid #b8c7dd;
          padding: 0.52rem 0.6rem;
          background: #fff;
          color: var(--oban-text);
          font-size: 0.9rem;
        }

        .oban-ui-input:focus {
          outline: none;
          border-color: #0f766e;
          box-shadow: 0 0 0 3px rgba(15, 118, 110, 0.16);
        }

        .oban-ui-form-actions {
          margin-top: 0.85rem;
          display: flex;
          flex-wrap: wrap;
          gap: 0.55rem;
        }

        .oban-ui-jobs-toolbar {
          margin-top: 0.85rem;
          display: flex;
          align-items: flex-end;
          gap: 0.6rem;
          flex-wrap: wrap;
        }

        .oban-ui-jobs-toolbar-field {
          display: flex;
          flex-direction: column;
          gap: 0.22rem;
          flex: 1 1 180px;
        }

        .oban-ui-jobs-toolbar-field span {
          font-size: 0.7rem;
          text-transform: uppercase;
          letter-spacing: 0.07em;
          color: var(--oban-muted);
          font-weight: 700;
        }

        .oban-ui-jobs-toolbar-actions {
          display: flex;
          gap: 0.45rem;
          align-items: center;
        }

        .oban-ui-jobs-bulk-bar {
          margin-top: 0.62rem;
          border: 1px solid #d7e4f4;
          border-radius: 12px;
          background: #f7fbff;
          padding: 0.48rem 0.54rem;
          display: flex;
          justify-content: space-between;
          align-items: center;
          gap: 0.6rem;
          flex-wrap: wrap;
        }

        .oban-ui-jobs-bulk-count {
          color: #2d4667;
          font-size: 0.78rem;
          font-weight: 700;
        }

        .oban-ui-jobs-bulk-actions {
          display: flex;
          gap: 0.35rem;
          align-items: center;
          flex-wrap: wrap;
        }

        .oban-ui-btn {
          border: 1px solid transparent;
          border-radius: 11px;
          padding: 0.5rem 0.78rem;
          font-weight: 700;
          font-size: 0.82rem;
          cursor: pointer;
          transition: transform 110ms ease, filter 110ms ease;
        }

        .oban-ui-btn:hover {
          transform: translateY(-1px);
          filter: brightness(0.98);
        }

        .oban-ui-btn--primary {
          background: linear-gradient(135deg, #0f766e, #0ea5a4);
          color: #fff;
        }

        .oban-ui-btn--secondary {
          background: #f4f8ff;
          border-color: #ccd9ec;
          color: #274264;
          text-decoration: none;
          display: inline-flex;
          align-items: center;
        }

        .oban-ui-btn--tiny {
          padding: 0.36rem 0.52rem;
          border-radius: 9px;
          font-size: 0.72rem;
          font-weight: 700;
        }

        .oban-ui-btn--pause {
          background: #fff6e7;
          color: var(--oban-warn);
          border-color: #f4d7a6;
        }

        .oban-ui-btn--resume {
          background: #e9f8ee;
          color: var(--oban-good);
          border-color: #b8e6c3;
        }

        .oban-ui-btn--retry {
          background: #e7f0ff;
          color: #1e40af;
          border-color: #b6ccff;
        }

        .oban-ui-btn--cancel {
          background: #fff5e8;
          color: #b45309;
          border-color: #f6d4a8;
        }

        .oban-ui-btn--delete {
          background: #ffecf0;
          color: #be123c;
          border-color: #f8bfcc;
        }

        .oban-ui-btn--disabled,
        .oban-ui-btn--disabled:hover {
          background: #eef2f8;
          color: #91a2bc;
          border-color: #dde5f1;
          cursor: not-allowed;
          transform: none;
        }

        .oban-ui-queue-list {
          list-style: none;
          margin: 0.75rem 0 0;
          padding: 0;
          display: grid;
          gap: 0.56rem;
          overflow: auto;
          min-height: 0;
          max-height: min(66dvh, 760px);
        }

        .oban-ui-queue-item {
          border: 1px solid var(--oban-stroke);
          border-radius: 12px;
          background: rgba(255, 255, 255, 0.95);
          padding: 0.62rem 0.68rem;
        }

        .oban-ui-queue-head {
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 0.5rem;
        }

        .oban-ui-queue-name {
          font-weight: 700;
          font-size: 0.86rem;
          overflow-wrap: anywhere;
        }

        .oban-ui-queue-status {
          border: 1px solid transparent;
          border-radius: 999px;
          padding: 0.16rem 0.5rem;
          font-size: 0.66rem;
          text-transform: uppercase;
          letter-spacing: 0.06em;
          font-weight: 700;
          white-space: nowrap;
        }

        .oban-ui-queue-status--running {
          background: #e8fce8;
          border-color: #bbf7d0;
          color: #166534;
        }

        .oban-ui-queue-status--paused {
          background: #fff7e8;
          border-color: #fcd59a;
          color: #b45309;
        }

        .oban-ui-queue-status--inactive {
          background: #f4f4f5;
          border-color: #e4e4e7;
          color: #52525b;
        }

        .oban-ui-queue-status--external {
          background: #eef2ff;
          border-color: #c7d2fe;
          color: #3730a3;
        }

        .oban-ui-queue-metrics {
          margin-top: 0.44rem;
          display: flex;
          gap: 0.62rem;
          color: var(--oban-muted);
          font-size: 0.74rem;
        }

        .oban-ui-queue-metrics strong {
          color: var(--oban-text);
          margin-left: 0.23rem;
        }

        .oban-ui-queue-actions {
          margin-top: 0.5rem;
          display: flex;
          gap: 0.34rem;
        }

        .oban-ui-queue-bulk-actions {
          display: flex;
          gap: 0.35rem;
          align-items: center;
        }

        .oban-ui-table-wrap {
          margin-top: 0.78rem;
          border-radius: 13px;
          overflow: auto;
          border: 1px solid var(--oban-stroke);
          background: #fff;
          max-height: min(62dvh, 760px);
        }

        .oban-ui-table {
          width: 100%;
          min-width: 860px;
          border-collapse: collapse;
          font-size: 0.82rem;
        }

        .oban-ui-select-col {
          width: 42px;
          text-align: center;
        }

        .oban-ui-select-checkbox {
          width: 16px;
          height: 16px;
          border-radius: 4px;
          cursor: pointer;
          accent-color: #0f766e;
        }

        .oban-ui-table th {
          text-align: left;
          position: sticky;
          top: 0;
          background: #f0f5ff;
          color: #2f4261;
          font-size: 0.69rem;
          letter-spacing: 0.08em;
          text-transform: uppercase;
          padding: 0.62rem 0.64rem;
          border-bottom: 1px solid var(--oban-stroke);
          z-index: 1;
        }

        .oban-ui-table td {
          padding: 0.62rem 0.64rem;
          border-bottom: 1px solid #ecf1f9;
          color: #193152;
          vertical-align: middle;
        }

        .oban-ui-table tr:hover td {
          background: #f8fbff;
        }

        .oban-ui-job-row-cell--open {
          cursor: pointer;
          transition: background-color 120ms ease;
        }

        .oban-ui-job-row-cell--open:hover {
          background: #eef5ff !important;
        }

        .oban-ui-menu {
          position: relative;
          display: inline-block;
        }

        .oban-ui-menu-trigger {
          list-style: none;
          border: 1px solid #cfdaea;
          background: #f4f8ff;
          color: #243c5b;
          width: 32px;
          height: 28px;
          border-radius: 8px;
          font-weight: 800;
          font-size: 0.8rem;
          cursor: pointer;
          display: inline-flex;
          align-items: center;
          justify-content: center;
          line-height: 1;
        }

        .oban-ui-menu-trigger::-webkit-details-marker {
          display: none;
        }

        .oban-ui-menu[open] .oban-ui-menu-trigger {
          border-color: #a8bbd7;
          background: #e9f1ff;
        }

        .oban-ui-menu-list {
          position: absolute;
          right: 0;
          top: 34px;
          min-width: 138px;
          border: 1px solid var(--oban-stroke);
          border-radius: 10px;
          background: #fff;
          box-shadow: 0 22px 30px -22px rgba(16, 33, 61, 0.75);
          overflow: hidden;
          z-index: 5;
        }

        .oban-ui-menu-item {
          width: 100%;
          border: 0;
          border-bottom: 1px solid #edf2f9;
          background: #fff;
          text-align: left;
          padding: 0.45rem 0.6rem;
          font-size: 0.78rem;
          cursor: pointer;
          color: #1d3657;
          font-weight: 600;
        }

        .oban-ui-menu-item:last-child {
          border-bottom: 0;
        }

        .oban-ui-menu-item:hover {
          background: #f7faff;
        }

        .oban-ui-menu-item--retry {
          color: #1e40af;
        }

        .oban-ui-menu-item--cancel {
          color: #b45309;
        }

        .oban-ui-menu-item--delete {
          color: #be123c;
        }

        .oban-ui-menu-item--details {
          color: #0f766e;
        }

        .oban-ui-table-empty {
          text-align: center;
          color: var(--oban-muted);
          padding: 1.2rem !important;
        }

        .oban-ui-badge {
          display: inline-flex;
          align-items: center;
          border-radius: 999px;
          padding: 0.18rem 0.48rem;
          font-size: 0.67rem;
          letter-spacing: 0.04em;
          text-transform: uppercase;
          font-weight: 700;
          border: 1px solid transparent;
        }

        .oban-ui-badge--available {
          background: #ecfeff;
          color: #0e7490;
          border-color: #a5f3fc;
        }

        .oban-ui-badge--scheduled {
          background: #e6f0ff;
          color: #1d4ed8;
          border-color: #bfdbfe;
        }

        .oban-ui-badge--executing {
          background: #e8fce8;
          color: #15803d;
          border-color: #bbf7d0;
        }

        .oban-ui-badge--retryable {
          background: #fff8e7;
          color: #a16207;
          border-color: #fde68a;
        }

        .oban-ui-badge--completed {
          background: #e9eef8;
          color: #334155;
          border-color: #cbd5e1;
        }

        .oban-ui-badge--cancelled {
          background: #f3f4f6;
          color: #52525b;
          border-color: #d4d4d8;
        }

        .oban-ui-badge--discarded {
          background: #ffe9f0;
          color: #be123c;
          border-color: #fda4af;
        }

        .oban-ui-badge--unknown {
          background: #ede9fe;
          color: #6d28d9;
          border-color: #ddd6fe;
        }

        .oban-ui-mono {
          font-family: "JetBrains Mono", "SFMono-Regular", Menlo, monospace;
          font-size: 0.74rem;
        }

        .oban-ui-pagination {
          margin-top: 0.82rem;
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 0.4rem;
          flex-wrap: wrap;
        }

        .oban-ui-pagination-status {
          color: var(--oban-muted);
          font-size: 0.79rem;
          font-weight: 600;
        }

        .oban-ui-help-link {
          border: 0;
          background: transparent;
          color: #0f766e;
          font-size: 0.7rem;
          font-weight: 700;
          cursor: pointer;
          padding: 0;
          text-decoration: underline;
          text-decoration-color: rgba(15, 118, 110, 0.35);
        }

        .oban-ui-modal-backdrop {
          position: fixed;
          inset: 0;
          z-index: 28;
          background: rgba(10, 19, 34, 0.42);
        }

        .oban-ui-modal {
          position: fixed;
          z-index: 29;
          inset: auto;
          top: 50%;
          left: 50%;
          transform: translate(-50%, -50%);
          width: min(640px, calc(100vw - 2rem));
          max-height: calc(100dvh - 2rem);
          overflow: auto;
          border: 1px solid #d7e3f3;
          border-radius: 16px;
          background: #ffffff;
          box-shadow: 0 40px 60px -42px rgba(16, 33, 61, 0.85);
          padding: 1rem;
        }

        .oban-ui-modal-title {
          margin: 0;
          font-size: 1.1rem;
        }

        .oban-ui-modal-copy {
          margin: 0.6rem 0 0;
          color: var(--oban-muted);
          font-size: 0.87rem;
          line-height: 1.42;
        }

        .oban-ui-modal-list {
          margin: 0.65rem 0 0;
          padding: 0 0 0 1rem;
          color: #233e60;
          font-size: 0.85rem;
        }

        .oban-ui-modal-list li {
          margin-bottom: 0.36rem;
        }

        .oban-ui-modal-pre {
          margin: 0.6rem 0 0;
          padding: 0.6rem;
          border-radius: 10px;
          background: #f7faff;
          border: 1px solid #dce8f7;
          font-size: 0.78rem;
          font-family: "JetBrains Mono", "SFMono-Regular", Menlo, monospace;
          white-space: pre-wrap;
          line-height: 1.5;
        }

        .oban-ui-modal-actions {
          margin-top: 0.75rem;
          display: flex;
          justify-content: flex-end;
        }

        .oban-ui-drawer-backdrop {
          position: fixed;
          inset: 0;
          background: rgba(10, 19, 34, 0.48);
          z-index: 20;
          animation: oban-backdrop-in 170ms ease-out both;
        }

        .oban-ui-drawer {
          position: fixed;
          top: 0;
          right: 0;
          width: min(560px, 94vw);
          height: 100vh;
          z-index: 21;
          background: #f8fbff;
          border-left: 1px solid #d5e2f3;
          box-shadow: -24px 0 40px -26px rgba(16, 33, 61, 0.75);
          display: flex;
          flex-direction: column;
          overflow: hidden;
          animation: oban-drawer-in 210ms cubic-bezier(0.2, 0.8, 0.2, 1) both;
        }

        @keyframes oban-backdrop-in {
          from {
            opacity: 0;
          }

          to {
            opacity: 1;
          }
        }

        @keyframes oban-drawer-in {
          from {
            opacity: 0;
            transform: translateX(24px);
          }

          to {
            opacity: 1;
            transform: translateX(0);
          }
        }

        .oban-ui-drawer-header {
          padding: 0.92rem 1rem;
          border-bottom: 1px solid #dbe7f7;
          display: flex;
          justify-content: space-between;
          align-items: flex-start;
          gap: 0.7rem;
          position: sticky;
          top: 0;
          z-index: 1;
          background: #f8fbff;
        }

        .oban-ui-drawer-title {
          margin: 0.3rem 0 0;
          font-size: 1.2rem;
        }

        .oban-ui-drawer-close {
          border: 1px solid #cdd9eb;
          background: #fff;
          color: #223959;
          border-radius: 10px;
          padding: 0.4rem 0.64rem;
          font-size: 0.78rem;
          cursor: pointer;
          font-weight: 700;
        }

        .oban-ui-drawer-body {
          padding: 0.9rem 1rem 1.1rem;
          overflow-y: auto;
          overflow-x: hidden;
          flex: 1 1 auto;
          min-height: 0;
          overscroll-behavior: contain;
          -webkit-overflow-scrolling: touch;
          display: grid;
          gap: 0.72rem;
        }

        .oban-ui-detail-grid {
          margin: 0;
          display: grid;
          grid-template-columns: repeat(2, minmax(0, 1fr));
          gap: 0.55rem;
        }

        .oban-ui-detail-grid div {
          border: 1px solid #dde7f5;
          border-radius: 10px;
          background: #fff;
          padding: 0.48rem 0.54rem;
        }

        .oban-ui-detail-grid dt {
          font-size: 0.67rem;
          color: var(--oban-muted);
          text-transform: uppercase;
          letter-spacing: 0.07em;
          font-weight: 700;
          margin-bottom: 0.2rem;
        }

        .oban-ui-detail-grid dd {
          margin: 0;
          font-size: 0.82rem;
          overflow-wrap: anywhere;
        }

        .oban-ui-detail-section {
          border: 1px solid #dde7f5;
          border-radius: 12px;
          background: #fff;
          overflow: hidden;
        }

        .oban-ui-detail-section h4 {
          margin: 0;
          padding: 0.5rem 0.64rem;
          border-bottom: 1px solid #edf2f9;
          background: #f8fbff;
          font-size: 0.75rem;
          text-transform: uppercase;
          letter-spacing: 0.08em;
          color: var(--oban-muted);
        }

        .oban-ui-detail-section pre {
          margin: 0;
          padding: 0.56rem 0.64rem;
          overflow: auto;
          white-space: pre-wrap;
          font-size: 0.72rem;
          font-family: "JetBrains Mono", "SFMono-Regular", Menlo, monospace;
          line-height: 1.4;
          color: #1b3352;
        }

        @media (max-width: 860px) {
          .oban-ui-hero {
            flex-direction: column;
            align-items: flex-start;
          }

          .oban-ui-hero-meta {
            justify-content: flex-start;
          }

          .oban-ui-jobs-toolbar-actions {
            width: 100%;
          }

          .oban-ui-jobs-bulk-actions {
            width: 100%;
          }

          .oban-ui-detail-grid {
            grid-template-columns: 1fr;
          }
        }

        @media (min-width: 1140px) {
          .oban-ui-main {
            grid-template-columns: 360px minmax(0, 1fr);
          }
        }
      </style>

      <div class="oban-ui-container">
        <header class="oban-ui-hero oban-ui-reveal">
          <div>
            <p class="oban-ui-eyebrow">Queue Control Center</p>
            <h1 class="oban-ui-title">Oban Control Room</h1>
            <p class="oban-ui-subtitle">
              Instance <strong>{inspect(@oban_name)}</strong>
            </p>
          </div>

          <div class="oban-ui-hero-meta">
            <button
              type="button"
              phx-click="toggle_runtime_activity"
              class="oban-ui-btn oban-ui-btn--secondary"
            >
              {if @show_runtime_activity, do: "Hide Runtime", else: "Show Runtime"}
            </button>
            <span class="oban-ui-metric-pill">Total jobs <strong>{@total_jobs}</strong></span>
            <span class="oban-ui-metric-pill">Current page <strong>{@filters.page}</strong></span>
            <span class="oban-ui-metric-pill">Pages <strong>{@total_pages}</strong></span>
          </div>
        </header>

        <section class="oban-ui-reveal oban-ui-reveal--2">
          <form phx-submit="filter" class="oban-ui-state-grid">
            <input type="hidden" name="queue" value={@filters.queue || ""} />
            <input type="hidden" name="worker" value={@filters.worker || ""} />
            <input type="hidden" name="search" value={@filters.search || ""} />

            <%= for state <- ["all" | Filters.states()] do %>
              <button
                type="submit"
                name="state"
                value={state}
                class={state_card_class(state, @filters.state)}
              >
                <span class="oban-ui-state-card__name">{state}</span>
                <span class="oban-ui-state-card__value">{Map.get(@state_counts, state, 0)}</span>
              </button>
            <% end %>
          </form>
        </section>

        <%= if @show_runtime_activity do %>
          <section class="oban-ui-runtime-panel oban-ui-reveal oban-ui-reveal--3">
            <div class="oban-ui-runtime-head">
              <div>
                <h2 class="oban-ui-panel-title">Runtime Activity</h2>
                <p class="oban-ui-panel-subtitle">Live state trend over recent refreshes</p>
              </div>

              <form phx-change="set_runtime_interval">
                <select name="interval" class="oban-ui-runtime-select">
                  <%= for option <- @runtime_interval_options do %>
                    <option selected={@runtime_refresh_ms == option.value} value={option.value}>
                      {option.label}
                    </option>
                  <% end %>
                </select>
              </form>
            </div>

            <div class="oban-ui-runtime-chart-wrap">
              <svg
                class="oban-ui-runtime-chart"
                viewBox={"0 0 #{@runtime_chart.width} #{@runtime_chart.height}"}
              >
                <%= for tick <- @runtime_chart.y_ticks do %>
                  <line
                    class="oban-ui-runtime-grid-line"
                    x1={@runtime_chart.left}
                    y1={runtime_y(tick, @runtime_chart)}
                    x2={@runtime_chart.left + @runtime_chart.plot_w}
                    y2={runtime_y(tick, @runtime_chart)}
                  />
                  <text
                    class="oban-ui-runtime-grid-label"
                    x="6"
                    y={runtime_y(tick, @runtime_chart) + 4}
                  >
                    {tick}
                  </text>
                <% end %>

                <%= for line <- @runtime_chart.lines do %>
                  <polyline
                    class="oban-ui-runtime-line"
                    stroke={line.metric.color}
                    points={line.points}
                  />
                <% end %>
              </svg>
            </div>

            <%= if !@runtime_chart.has_data? do %>
              <p class="oban-ui-runtime-empty">Collecting points for chart, wait for the next refresh tick.</p>
            <% end %>

            <div class="oban-ui-runtime-footer">
              <div class="oban-ui-runtime-legend">
                <%= for line <- @runtime_chart.lines do %>
                  <span class="oban-ui-runtime-legend-item">
                    <span class="oban-ui-runtime-dot" style={"background: #{line.metric.color};"}></span>
                    {line.metric.label}: {line.latest}
                  </span>
                <% end %>
              </div>

              <span class="oban-ui-runtime-range">
                {@runtime_chart.first_time} - {@runtime_chart.last_time}
              </span>
            </div>
          </section>
        <% end %>

        <section class="oban-ui-main oban-ui-reveal oban-ui-reveal--3">
          <div class="oban-ui-stack">
            <article class="oban-ui-panel oban-ui-panel--queues">
              <div class="oban-ui-panel-head">
                <div>
                  <h2 class="oban-ui-panel-title">Queues</h2>
                  <p class="oban-ui-panel-subtitle">Configured and observed queues</p>
                </div>
                <div class="oban-ui-queue-bulk-actions">
                  <button
                    type="button"
                    phx-click="queue_bulk_action"
                    phx-value-action="pause"
                    class="oban-ui-btn oban-ui-btn--tiny oban-ui-btn--pause"
                  >
                    Pause all
                  </button>
                  <button
                    type="button"
                    phx-click="queue_bulk_action"
                    phx-value-action="resume"
                    class="oban-ui-btn oban-ui-btn--tiny oban-ui-btn--resume"
                  >
                    Resume all
                  </button>
                </div>
              </div>

              <ul class="oban-ui-queue-list">
                <%= for queue <- @queues do %>
                  <li class="oban-ui-queue-item">
                    <div class="oban-ui-queue-head">
                      <span class="oban-ui-queue-name">{queue.name}</span>
                      <span class={queue_status_class(queue.status)}>{queue_status_label(queue.status)}</span>
                    </div>

                    <div class="oban-ui-queue-metrics">
                      <span>Pending <strong>{queue.pending}</strong></span>
                      <span>Executing <strong>{queue.running}</strong></span>
                    </div>

                    <div class="oban-ui-queue-actions">
                      <%= if queue.next_action do %>
                        <button
                          type="button"
                          phx-click="queue_action"
                          phx-value-queue={queue.name}
                          phx-value-action={queue.next_action}
                          class={queue_action_button_class(queue.next_action)}
                        >
                          {String.capitalize(queue.next_action)}
                        </button>
                      <% else %>
                        <span class="oban-ui-panel-subtitle">No action available</span>
                      <% end %>
                    </div>
                  </li>
                <% end %>
              </ul>
            </article>
          </div>

          <article class="oban-ui-panel oban-ui-panel--jobs">
            <h2 class="oban-ui-panel-title">Jobs</h2>
            <p class="oban-ui-panel-subtitle">Most recent jobs first</p>

            <%= if Phoenix.Flash.get(@flash, :info) do %>
              <p class="oban-ui-flash oban-ui-flash--info">{Phoenix.Flash.get(@flash, :info)}</p>
            <% end %>

            <%= if Phoenix.Flash.get(@flash, :error) do %>
              <p class="oban-ui-flash oban-ui-flash--error">
                {Phoenix.Flash.get(@flash, :error)}
              </p>
            <% end %>

            <form phx-submit="filter" class="oban-ui-jobs-toolbar">
              <input type="hidden" name="state" value={@filters.state} />
              <label class="oban-ui-jobs-toolbar-field">
                <span>Queue</span>
                <select name="queue" class="oban-ui-input">
                  <option selected={is_nil(@filters.queue)} value="">all</option>
                  <%= for queue <- Enum.map(@queues, & &1.name) do %>
                    <option selected={@filters.queue == queue} value={queue}>{queue}</option>
                  <% end %>
                </select>
              </label>

              <label class="oban-ui-jobs-toolbar-field">
                <span>Worker</span>
                <select name="worker" class="oban-ui-input">
                  <option selected={is_nil(@filters.worker)} value="">all workers</option>
                  <%= for worker <- @workers do %>
                    <option selected={@filters.worker == worker} value={worker}>{worker}</option>
                  <% end %>
                </select>
              </label>

              <label class="oban-ui-jobs-toolbar-field">
                <span>
                  Search args
                  <button type="button" phx-click="open_args_help" class="oban-ui-help-link">
                    how it works
                  </button>
                </span>
                <input type="text" name="search" value={@filters.search} class="oban-ui-input" />
              </label>

              <div class="oban-ui-jobs-toolbar-actions">
                <button type="submit" class="oban-ui-btn oban-ui-btn--primary">Apply</button>
                <a href={build_path(@current_path, %{"state" => @filters.state})} class="oban-ui-btn oban-ui-btn--secondary">
                  Reset
                </a>
                <button type="button" phx-click="select_page_jobs" class="oban-ui-btn oban-ui-btn--secondary">
                  Select page
                </button>
                <button type="button" phx-click="clear_job_selection" class="oban-ui-btn oban-ui-btn--secondary">
                  Clear
                </button>
              </div>
            </form>

            <%= if MapSet.size(@selected_job_ids) > 0 do %>
              <div class="oban-ui-jobs-bulk-bar">
                <span class="oban-ui-jobs-bulk-count">Selected: {MapSet.size(@selected_job_ids)}</span>
                <div class="oban-ui-jobs-bulk-actions">
                  <button
                    type="button"
                    phx-click="bulk_job_action"
                    phx-value-action="retry"
                    class="oban-ui-btn oban-ui-btn--tiny oban-ui-btn--retry"
                  >
                    Retry selected
                  </button>
                  <button
                    type="button"
                    phx-click="bulk_job_action"
                    phx-value-action="cancel"
                    class="oban-ui-btn oban-ui-btn--tiny oban-ui-btn--cancel"
                  >
                    Cancel selected
                  </button>
                  <button
                    type="button"
                    phx-click="bulk_job_action"
                    phx-value-action="delete"
                    class="oban-ui-btn oban-ui-btn--tiny oban-ui-btn--delete"
                  >
                    Delete selected
                  </button>
                </div>
              </div>
            <% end %>

            <div class="oban-ui-table-wrap">
              <table class="oban-ui-table">
                <thead>
                  <tr>
                    <th class="oban-ui-select-col"></th>
                    <th>ID</th>
                    <th>State</th>
                    <th>Queue</th>
                    <th>Worker</th>
                    <th>Attempt</th>
                    <th>Scheduled</th>
                    <th>Actions</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for job <- @jobs do %>
                    <tr>
                      <td class="oban-ui-select-col">
                        <input
                          type="checkbox"
                          class="oban-ui-select-checkbox"
                          checked={selected_job?(@selected_job_ids, job.id)}
                          phx-click="toggle_job_select"
                          phx-value-job_id={job.id}
                        />
                      </td>
                      <td
                        class="oban-ui-mono oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        {job.id}
                      </td>
                      <td
                        class="oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        <span class={state_badge_class(job.state)}>{job.state}</span>
                      </td>
                      <td
                        class="oban-ui-mono oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        {job.queue}
                      </td>
                      <td
                        class="oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        {job.worker}
                      </td>
                      <td
                        class="oban-ui-mono oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        {job.attempt}/{job.max_attempts}
                      </td>
                      <td
                        class="oban-ui-mono oban-ui-job-row-cell--open"
                        phx-click="open_job_details"
                        phx-value-job_id={job.id}
                      >
                        {format_datetime(job.scheduled_at)}
                      </td>
                      <td>
                        <details class="oban-ui-menu">
                          <summary class="oban-ui-menu-trigger">...</summary>
                          <div class="oban-ui-menu-list">
                            <button
                              type="button"
                              phx-click="open_job_details"
                              phx-value-job_id={job.id}
                              class={menu_item_class("details")}
                            >
                              Details
                            </button>
                            <%= for action <- Jobs.available_job_actions(job.state) do %>
                              <button
                                type="button"
                                phx-click="job_action"
                                phx-value-job_id={job.id}
                                phx-value-action={action}
                                class={menu_item_class(action)}
                              >
                                {job_action_label(action)}
                              </button>
                            <% end %>
                          </div>
                        </details>
                      </td>
                    </tr>
                  <% end %>

                  <%= if Enum.empty?(@jobs) do %>
                    <tr>
                      <td colspan="8" class="oban-ui-table-empty">No jobs for selected filters</td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>

            <div class="oban-ui-pagination">
              <button
                type="button"
                phx-click="paginate"
                phx-value-page={max(@filters.page - 1, 1)}
                disabled={@filters.page <= 1}
                class={pagination_button_class(@filters.page > 1)}
              >
                Previous
              </button>

              <span class="oban-ui-pagination-status">Page {@filters.page} / {@total_pages}</span>

              <button
                type="button"
                phx-click="paginate"
                phx-value-page={min(@filters.page + 1, @total_pages)}
                disabled={@filters.page >= @total_pages}
                class={pagination_button_class(@filters.page < @total_pages)}
              >
                Next
              </button>
            </div>
          </article>
        </section>

        <%= if @show_args_help do %>
          <div class="oban-ui-modal-backdrop" phx-click="close_args_help"></div>
          <section class="oban-ui-modal">
            <h3 class="oban-ui-modal-title">How args filter works</h3>
            <p class="oban-ui-modal-copy">
              Search checks a text representation of job arguments (`args`) using case-insensitive match.
            </p>
            <ul class="oban-ui-modal-list">
              <li>Search by key: <code>student_id</code></li>
              <li>Search by value: <code>mixpanel</code> or <code>12345</code></li>
              <li>You can use partial text, not only exact matches</li>
            </ul>
            <pre class="oban-ui-modal-pre">Examples:
    student_id
    \"email\":\"user@example.com\"
    order_987
    \"queue\":\"api_data_sync\"</pre>
            <p class="oban-ui-modal-copy">
              Tip: first choose a queue and worker, then apply args search for faster narrowing.
            </p>
            <div class="oban-ui-modal-actions">
              <button type="button" phx-click="close_args_help" class="oban-ui-btn oban-ui-btn--primary">
                Got it
              </button>
            </div>
          </section>
        <% end %>

        <%= if @selected_job do %>
          <div class="oban-ui-drawer-backdrop" phx-click="close_job_details"></div>
          <aside class="oban-ui-drawer">
            <div class="oban-ui-drawer-header">
              <div>
                <p class="oban-ui-eyebrow">Job details</p>
                <h3 class="oban-ui-drawer-title">##{@selected_job.id}</h3>
              </div>
              <button type="button" phx-click="close_job_details" class="oban-ui-drawer-close">Close</button>
            </div>

            <div class="oban-ui-drawer-body">
              <dl class="oban-ui-detail-grid">
                <div>
                  <dt>State</dt>
                  <dd><span class={state_badge_class(@selected_job.state)}>{@selected_job.state}</span></dd>
                </div>
                <div>
                  <dt>Queue</dt>
                  <dd class="oban-ui-mono">{@selected_job.queue}</dd>
                </div>
                <div>
                  <dt>Worker</dt>
                  <dd>{@selected_job.worker}</dd>
                </div>
                <div>
                  <dt>Attempts</dt>
                  <dd class="oban-ui-mono">{@selected_job.attempt}/{@selected_job.max_attempts}</dd>
                </div>
                <div>
                  <dt>Inserted</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.inserted_at)}</dd>
                </div>
                <div>
                  <dt>Scheduled</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.scheduled_at)}</dd>
                </div>
                <div>
                  <dt>Attempted</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.attempted_at)}</dd>
                </div>
                <div>
                  <dt>Completed</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.completed_at)}</dd>
                </div>
                <div>
                  <dt>Cancelled</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.cancelled_at)}</dd>
                </div>
                <div>
                  <dt>Discarded</dt>
                  <dd class="oban-ui-mono">{format_datetime(@selected_job.discarded_at)}</dd>
                </div>
              </dl>

              <section class="oban-ui-detail-section">
                <h4>Args</h4>
                <pre>{pretty_term(@selected_job.args)}</pre>
              </section>

              <section class="oban-ui-detail-section">
                <h4>Meta</h4>
                <pre>{pretty_term(@selected_job.meta)}</pre>
              </section>

              <section class="oban-ui-detail-section">
                <h4>Errors</h4>
                <pre>{pretty_term(@selected_job.errors)}</pre>
              </section>
            </div>
          </aside>
        <% end %>
      </div>
    </div>
    """
  end

  defp refresh(socket) do
    params = Filters.to_params(socket.assigns.filters)
    push_patch(socket, to: build_path(socket.assigns.current_path, params))
  end

  defp build_path(path, params) do
    query =
      params
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> URI.encode_query()

    if query == "" do
      path
    else
      "#{path}?#{query}"
    end
  end

  defp refresh_dashboard(socket, filters) do
    dashboard = Jobs.fetch_dashboard(socket.assigns.oban_name, filters)

    selected_job =
      case socket.assigns.selected_job do
        %{id: job_id} -> Jobs.get_job(socket.assigns.oban_name, job_id)
        _ -> nil
      end

    socket
    |> assign(:jobs, dashboard.jobs)
    |> assign(:state_counts, dashboard.state_counts)
    |> assign(:queues, dashboard.queues)
    |> assign(:workers, dashboard.workers)
    |> assign(:total_jobs, dashboard.total_jobs)
    |> assign(:total_pages, dashboard.total_pages)
    |> assign(:selected_job, selected_job)
    |> maybe_append_runtime_snapshot(dashboard.state_counts)
  end

  defp maybe_append_runtime_snapshot(socket, state_counts) do
    if socket.assigns.show_runtime_activity do
      append_runtime_snapshot(socket, state_counts)
    else
      socket
    end
  end

  defp maybe_seed_runtime_snapshot(socket) do
    state_counts = socket.assigns.state_counts

    if socket.assigns.show_runtime_activity and socket.assigns.runtime_series == [] and
         state_counts != %{} do
      append_runtime_snapshot(socket, state_counts)
    else
      socket
    end
  end

  defp append_runtime_snapshot(socket, state_counts) do
    point = %{
      at: DateTime.utc_now(),
      available: Map.get(state_counts, "available", 0),
      executing: Map.get(state_counts, "executing", 0),
      retryable: Map.get(state_counts, "retryable", 0),
      completed: Map.get(state_counts, "completed", 0),
      all: Map.get(state_counts, "all", 0)
    }

    series =
      socket.assigns.runtime_series
      |> Kernel.++([point])
      |> Enum.take(-socket.assigns.runtime_points_limit)

    socket
    |> assign(:runtime_series, series)
    |> assign(:runtime_chart, runtime_chart(series))
  end

  defp maybe_schedule_runtime_tick(socket) do
    if connected?(socket) do
      if ref = socket.assigns.runtime_timer_ref do
        Process.cancel_timer(ref)
      end

      if socket.assigns.show_runtime_activity do
        ref = Process.send_after(self(), :runtime_tick, socket.assigns.runtime_refresh_ms)
        assign(socket, :runtime_timer_ref, ref)
      else
        assign(socket, :runtime_timer_ref, nil)
      end
    else
      socket
    end
  end

  defp runtime_chart(series) do
    width = 720
    height = 220
    left = 44
    top = 14
    right = 10
    bottom = 26
    plot_w = width - left - right
    plot_h = height - top - bottom

    values =
      for point <- series, metric <- @runtime_metrics do
        Map.get(point, metric.key, 0)
      end

    max_y = values |> Enum.max(fn -> 1 end) |> max(1)

    lines =
      Enum.map(@runtime_metrics, fn metric ->
        %{
          metric: metric,
          points: metric_points(series, metric.key, left, top, plot_w, plot_h, max_y),
          latest: latest_metric_value(series, metric.key)
        }
      end)

    y_ticks =
      [0, div(max_y, 2), max_y]
      |> Enum.uniq()
      |> Enum.sort(:desc)

    %{
      width: width,
      height: height,
      left: left,
      top: top,
      plot_w: plot_w,
      plot_h: plot_h,
      y_ticks: y_ticks,
      lines: lines,
      max_y: max_y,
      has_data?: length(series) > 1,
      first_time: format_runtime_time(List.first(series)),
      last_time: format_runtime_time(List.last(series))
    }
  end

  defp metric_points([], _key, _left, _top, _plot_w, _plot_h, _max_y), do: ""

  defp metric_points(series, key, left, top, plot_w, plot_h, max_y) do
    size = length(series)

    series
    |> Enum.with_index()
    |> Enum.map(fn {point, index} ->
      x =
        if size == 1 do
          1.0 * (left + plot_w)
        else
          left + index * plot_w / (size - 1)
        end

      y = top + plot_h - Map.get(point, key, 0) * plot_h / max_y

      "#{Float.round(x, 1)},#{Float.round(y, 1)}"
    end)
    |> Enum.join(" ")
  end

  defp latest_metric_value([], _key), do: 0

  defp latest_metric_value(series, key) do
    series
    |> List.last()
    |> Map.get(key, 0)
  end

  defp runtime_y(value, chart) do
    chart.top + chart.plot_h - value * chart.plot_h / chart.max_y
  end

  defp format_runtime_time(nil), do: "--:--:--"
  defp format_runtime_time(%{at: %DateTime{} = at}), do: Calendar.strftime(at, "%H:%M:%S")

  defp runtime_interval_options do
    Enum.map(@runtime_intervals, fn interval ->
      %{value: interval, label: runtime_interval_label(interval)}
    end)
  end

  defp runtime_interval_label(interval) when interval < 60_000,
    do: "#{div(interval, 1000)}s"

  defp runtime_interval_label(interval), do: "#{div(interval, 60_000)}m"

  defp parse_runtime_interval(raw_interval, fallback) do
    interval = parse_positive_integer(raw_interval, fallback)

    if interval in @runtime_intervals do
      interval
    else
      fallback
    end
  end

  defp state_card_class(state, active_state) do
    active_class = if state == active_state, do: " oban-ui-state-card--active", else: ""
    "oban-ui-state-card#{active_class}"
  end

  defp state_badge_class(state)
       when state in ~w(available scheduled executing retryable completed cancelled discarded),
       do: "oban-ui-badge oban-ui-badge--#{state}"

  defp state_badge_class(_state), do: "oban-ui-badge oban-ui-badge--unknown"

  defp queue_action_button_class("pause"), do: "oban-ui-btn oban-ui-btn--tiny oban-ui-btn--pause"

  defp queue_action_button_class("resume"),
    do: "oban-ui-btn oban-ui-btn--tiny oban-ui-btn--resume"

  defp queue_action_button_class(_), do: "oban-ui-btn oban-ui-btn--tiny oban-ui-btn--secondary"

  defp queue_status_class("running"), do: "oban-ui-queue-status oban-ui-queue-status--running"
  defp queue_status_class("paused"), do: "oban-ui-queue-status oban-ui-queue-status--paused"
  defp queue_status_class("inactive"), do: "oban-ui-queue-status oban-ui-queue-status--inactive"
  defp queue_status_class("external"), do: "oban-ui-queue-status oban-ui-queue-status--external"
  defp queue_status_class(_), do: "oban-ui-queue-status oban-ui-queue-status--inactive"

  defp queue_status_label("running"), do: "running"
  defp queue_status_label("paused"), do: "paused"
  defp queue_status_label("inactive"), do: "inactive"
  defp queue_status_label("external"), do: "external"
  defp queue_status_label(_), do: "unknown"

  defp overlay_open?(selected_job, show_args_help),
    do: not is_nil(selected_job) or show_args_help

  defp selected_job?(selected_ids, job_id), do: MapSet.member?(selected_ids, job_id)

  defp menu_item_class("retry"), do: "oban-ui-menu-item oban-ui-menu-item--retry"
  defp menu_item_class("cancel"), do: "oban-ui-menu-item oban-ui-menu-item--cancel"
  defp menu_item_class("delete"), do: "oban-ui-menu-item oban-ui-menu-item--delete"
  defp menu_item_class("details"), do: "oban-ui-menu-item oban-ui-menu-item--details"
  defp menu_item_class(_), do: "oban-ui-menu-item"

  defp job_action_label("retry"), do: "Retry"
  defp job_action_label("cancel"), do: "Cancel"
  defp job_action_label("delete"), do: "Delete"
  defp job_action_label(action), do: String.capitalize(action)

  defp pagination_button_class(true), do: "oban-ui-btn oban-ui-btn--tiny oban-ui-btn--primary"
  defp pagination_button_class(false), do: "oban-ui-btn oban-ui-btn--tiny oban-ui-btn--disabled"

  defp format_datetime(nil), do: "-"

  defp format_datetime(%DateTime{} = date_time),
    do: Calendar.strftime(date_time, "%Y-%m-%d %H:%M:%S")

  defp format_datetime(%NaiveDateTime{} = naive),
    do: Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S")

  defp format_datetime(other), do: to_string(other)

  defp pretty_term(nil), do: "-"

  defp pretty_term(term),
    do: inspect(term, pretty: true, width: 110, limit: :infinity, printable_limit: :infinity)

  defp parse_positive_integer(value, _fallback) when is_integer(value) and value > 0, do: value

  defp parse_positive_integer(value, fallback) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> fallback
    end
  end

  defp parse_positive_integer(_, fallback), do: fallback

  defp maybe_add_bulk_stat(parts, 0, _label), do: parts
  defp maybe_add_bulk_stat(parts, count, label), do: parts ++ ["#{count} #{label}"]

  defp resolve_oban_name!(raw_oban_name) do
    with {:ok, oban_name} <- normalize_oban_name(raw_oban_name),
         :ok <- ensure_oban_available(oban_name) do
      oban_name
    else
      {:error, :invalid_oban_name} ->
        raise ArgumentError,
              "Invalid Oban name #{inspect(raw_oban_name)}. Pass the Oban instance atom in router options."

      {:error, :unknown_oban_name} ->
        raise ArgumentError,
              "Unknown Oban name #{inspect(raw_oban_name)}. Pass an existing atom, e.g. oban: MyApp.Oban."

      {:error, {:oban_unavailable, reason}} ->
        raise RuntimeError,
              "Oban instance #{inspect(raw_oban_name)} is unavailable: #{Exception.message(reason)}"
    end
  end

  defp ensure_oban_available(oban_name) do
    _config = Oban.config(oban_name)
    :ok
  rescue
    error -> {:error, {:oban_unavailable, error}}
  end

  defp normalize_oban_name(oban_name) when is_atom(oban_name), do: {:ok, oban_name}

  defp normalize_oban_name(oban_name) when is_binary(oban_name) do
    try do
      {:ok, String.to_existing_atom(oban_name)}
    rescue
      ArgumentError -> {:error, :unknown_oban_name}
    end
  end

  defp normalize_oban_name(_oban_name), do: {:error, :invalid_oban_name}
end
