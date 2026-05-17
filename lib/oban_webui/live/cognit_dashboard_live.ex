defmodule ObanWebUI.Live.CognitDashboardLive do
  @moduledoc """
  Cognit-based Oban jobs and queues management LiveView.

  This view intentionally does not set its own layout. Mount it from the host
  application's router/live_session so it is rendered inside the host layout.
  """

  use Phoenix.LiveView, container: {:div, class: "size-full flex flex-col"}
  use Cognit

  alias Cognit.LiveView, as: CognitLiveView
  alias ObanWebUI.Filters
  alias ObanWebUI.Jobs
  alias Phoenix.LiveView.JS

  @states ~w(all available scheduled executing retryable completed cancelled discarded)
  @queue_actions ~w(pause resume)
  @job_bulk_actions ~w(retry cancel delete)

  @impl true
  def mount(_params, session, socket) do
    oban_ui_session = Map.get(session, "oban_ui", %{})
    oban_name = resolve_oban_name!(Map.get(oban_ui_session, "oban_name", Oban))
    page_size = parse_positive_integer(Map.get(oban_ui_session, "page_size"), 25)

    {:ok,
     socket
     |> assign(:page_title, "Oban")
     |> assign(:active_tab, "jobs")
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
     |> assign(:selected_job_ids, MapSet.new())
     |> assign(:selected_queue_names, MapSet.new())
     |> assign(:states, @states)
     |> assign(:job_bulk_actions, @job_bulk_actions)
     |> assign(:queue_actions, @queue_actions)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    filters = Filters.from_params(params, socket.assigns.page_size)
    current_path = uri |> URI.parse() |> Map.get(:path, "")

    {:noreply,
     socket
     |> assign(:active_tab, parse_tab(Map.get(params, "tab")))
     |> assign(:filters, filters)
     |> assign(:current_path, current_path)
     |> refresh_dashboard(filters)
     |> assign(:selected_job, nil)
     |> assign(:selected_job_ids, MapSet.new())}
  end

  @impl true
  def handle_event("filter", params, socket) do
    new_filters =
      params
      |> Map.take(["state", "queue", "worker", "search"])
      |> Map.put("page", "1")
      |> Map.put("page_size", Integer.to_string(socket.assigns.filters.page_size))
      |> Map.put("tab", socket.assigns.active_tab)

    {:noreply, push_patch(socket, to: build_path(socket.assigns.current_path, new_filters))}
  end

  def handle_event("reset_filters", _params, socket) do
    {:noreply,
     push_patch(socket,
       to:
         build_path(socket.assigns.current_path, %{
           "page_size" => socket.assigns.page_size,
           "tab" => socket.assigns.active_tab
         })
     )}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    params =
      socket.assigns.filters
      |> Filters.to_params()
      |> Map.put("tab", parse_tab(tab))

    {:noreply, push_patch(socket, to: build_path(socket.assigns.current_path, params))}
  end

  def handle_event("paginate", params, socket) do
    page = parse_positive_integer(Map.get(params, "page"), socket.assigns.filters.page)
    page_size = parse_positive_integer(Map.get(params, "page_size"), socket.assigns.page_size)

    params =
      socket.assigns.filters
      |> Map.put(:page, page)
      |> Map.put(:page_size, page_size)
      |> Filters.to_params()
      |> Map.put("tab", socket.assigns.active_tab)

    {:noreply, push_patch(socket, to: build_path(socket.assigns.current_path, params))}
  end

  def handle_event("queue_action", %{"queue" => queue, "action" => action}, socket)
      when action in @queue_actions do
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

  def handle_event("queue_action", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unsupported queue action")}
  end

  def handle_event("queue_bulk_action", %{"action" => action}, socket)
      when action in @queue_actions do
    case Jobs.perform_all_queues_action(socket.assigns.oban_name, action) do
      :ok ->
        {:noreply, socket |> put_flash(:info, "Queue bulk action completed") |> refresh()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Queue bulk action failed: #{inspect(reason)}")}

      other ->
        {:noreply, put_flash(socket, :error, "Queue bulk action failed: #{inspect(other)}")}
    end
  end

  def handle_event("queue_bulk_action", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unsupported queue bulk action")}
  end

  def handle_event("toggle_queue_select", %{"queue" => queue}, socket) do
    selected =
      if MapSet.member?(socket.assigns.selected_queue_names, queue) do
        MapSet.delete(socket.assigns.selected_queue_names, queue)
      else
        MapSet.put(socket.assigns.selected_queue_names, queue)
      end

    {:noreply, assign(socket, :selected_queue_names, selected)}
  end

  def handle_event("select_all_queues", _params, socket) do
    selected =
      socket.assigns.queues
      |> Enum.filter(& &1.manageable?)
      |> Enum.map(& &1.name)
      |> MapSet.new()

    {:noreply, assign(socket, :selected_queue_names, selected)}
  end

  def handle_event("clear_queue_selection", _params, socket) do
    {:noreply, assign(socket, :selected_queue_names, MapSet.new())}
  end

  def handle_event("bulk_queue_action", %{"action" => action}, socket)
      when action in @queue_actions do
    queue_names = MapSet.to_list(socket.assigns.selected_queue_names)

    if queue_names == [] do
      {:noreply, put_flash(socket, :error, "Select queues first")}
    else
      {ok_count, fail_count} =
        Enum.reduce(queue_names, {0, 0}, fn queue_name, {ok_acc, fail_acc} ->
          case Jobs.perform_queue_action(socket.assigns.oban_name, queue_name, action) do
            :ok -> {ok_acc + 1, fail_acc}
            _ -> {ok_acc, fail_acc + 1}
          end
        end)

      message =
        ["Bulk #{action}: #{ok_count} ok"]
        |> maybe_add_bulk_stat(fail_count, "failed")
        |> Enum.join(", ")

      level = if fail_count > 0, do: :error, else: :info

      {:noreply,
       socket
       |> put_flash(level, message)
       |> assign(:selected_queue_names, MapSet.new())
       |> refresh()}
    end
  end

  def handle_event("bulk_queue_action", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unsupported queue bulk action")}
  end

  def handle_event("job_action", %{"job_id" => raw_job_id, "action" => action}, socket) do
    with {:ok, job_id} <- parse_job_id(raw_job_id),
         %{} = job <- Jobs.get_job(socket.assigns.oban_name, job_id),
         true <- Jobs.job_action_allowed?(job, action),
         :ok <- Jobs.perform_job_action(socket.assigns.oban_name, job_id, action) do
      {:noreply, socket |> put_flash(:info, "Job action completed") |> refresh()}
    else
      {:error, :invalid_job_id} ->
        {:noreply, put_flash(socket, :error, "Invalid job id")}

      nil ->
        {:noreply, put_flash(socket, :error, "Job #{raw_job_id} not found")}

      false ->
        {:noreply, put_flash(socket, :error, "Action is not available for this job")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Job action failed: #{inspect(reason)}")}

      other ->
        {:noreply, put_flash(socket, :error, "Job action failed: #{inspect(other)}")}
    end
  end

  def handle_event("open_job_details", %{"job_id" => raw_job_id}, socket) do
    case parse_job_id(raw_job_id) do
      {:ok, job_id} ->
        {:noreply,
         socket
         |> assign(:selected_job, Jobs.get_job(socket.assigns.oban_name, job_id))
         |> CognitLiveView.send_command("oban-webui-job-details", "open")}

      {:error, :invalid_job_id} ->
        {:noreply, put_flash(socket, :error, "Invalid job id")}
    end
  end

  def handle_event("close_job_details", _params, socket) do
    {:noreply,
     socket
     |> assign(:selected_job, nil)
     |> CognitLiveView.send_command("oban-webui-job-details", "close")}
  end

  def handle_event("toggle_job_select", %{"job_id" => raw_job_id}, socket) do
    with {:ok, job_id} <- parse_job_id(raw_job_id) do
      selected =
        if MapSet.member?(socket.assigns.selected_job_ids, job_id) do
          MapSet.delete(socket.assigns.selected_job_ids, job_id)
        else
          MapSet.put(socket.assigns.selected_job_ids, job_id)
        end

      {:noreply, assign(socket, :selected_job_ids, selected)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid job id")}
    end
  end

  def handle_event("select_page_jobs", _params, socket) do
    selected = socket.assigns.jobs |> Enum.map(& &1.id) |> MapSet.new()

    {:noreply, assign(socket, :selected_job_ids, selected)}
  end

  def handle_event("clear_job_selection", _params, socket) do
    {:noreply, assign(socket, :selected_job_ids, MapSet.new())}
  end

  def handle_event("bulk_job_action", %{"action" => action}, socket)
      when action in @job_bulk_actions do
    job_ids = MapSet.to_list(socket.assigns.selected_job_ids)

    if job_ids == [] do
      {:noreply, put_flash(socket, :error, "Select jobs first")}
    else
      jobs_by_id =
        socket.assigns.oban_name
        |> Jobs.get_jobs(job_ids)
        |> Map.new(&{&1.id, &1})

      {ok_count, skipped_count, missing_count, fail_count} =
        Enum.reduce(job_ids, {0, 0, 0, 0}, fn job_id, counts ->
          apply_bulk_job_action(
            socket.assigns.oban_name,
            jobs_by_id[job_id],
            job_id,
            action,
            counts
          )
        end)

      message =
        ["Bulk #{action}: #{ok_count} ok"]
        |> maybe_add_bulk_stat(skipped_count, "skipped")
        |> maybe_add_bulk_stat(missing_count, "missing")
        |> maybe_add_bulk_stat(fail_count, "failed")
        |> Enum.join(", ")

      level = if fail_count > 0 or missing_count > 0, do: :error, else: :info

      {:noreply,
       socket
       |> put_flash(level, message)
       |> assign(:selected_job_ids, MapSet.new())
       |> refresh()}
    end
  end

  def handle_event("bulk_job_action", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unsupported bulk action")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page>
      <.page_header title="Oban">
        <:actions>
          <div class="inline-flex h-10 items-center justify-center rounded-md bg-muted p-1 text-muted-foreground">
            <button
              type="button"
              phx-click={JS.push("switch_tab", value: %{tab: "jobs"})}
              class={top_tab_class(@active_tab, "jobs")}
            >
              Jobs
            </button>
            <button
              type="button"
              phx-click={JS.push("switch_tab", value: %{tab: "queues"})}
              class={top_tab_class(@active_tab, "queues")}
            >
              Queues
            </button>
          </div>
        </:actions>
      </.page_header>

      <.page_content class="gap-4">
        <.flash
          :if={message = Phoenix.Flash.get(@flash, :info)}
          id="oban-webui-info"
          kind="info"
          title={message}
        />
        <.flash
          :if={message = Phoenix.Flash.get(@flash, :error)}
          id="oban-webui-error"
          kind="error"
          title={message}
        />

        <div :if={@active_tab == "jobs"} class="space-y-3">
            <.form :let={f} for={filter_form(@filters)} phx-change="filter" phx-submit="filter">
              <div class="flex flex-wrap items-center gap-2">
                <.input
                  field={f[:search]}
                  placeholder="Search id, args, worker..."
                  class="h-9 min-w-64 flex-1"
                  phx-debounce="500"
                />
                <input type="hidden" name="state" value={@filters.state} />
                <select name="queue" class={inline_input_class()}>
                  <option value="">All queues</option>
                  <option :for={queue <- @queues} value={queue.name} selected={@filters.queue == queue.name}>
                    {queue.name}
                  </option>
                </select>
                <select name="worker" class={inline_input_class("min-w-52")}>
                  <option value="">All workers</option>
                  <option :for={worker <- @workers} value={worker} selected={@filters.worker == worker}>
                    {worker_name(worker)}
                  </option>
                </select>
                <.button type="button" variant="ghost" size="icon" phx-click="reset_filters" aria-label="Reset filters">
                  <.icon name="close" size="sm" />
                </.button>
              </div>
            </.form>

            <div
              class="grid w-full rounded-md bg-muted p-1 text-muted-foreground"
              style="grid-template-columns: repeat(8, minmax(0, 1fr));"
            >
              <button
                :for={state <- @states}
                type="button"
                phx-click="filter"
                phx-value-state={state}
                phx-value-queue={@filters.queue}
                phx-value-worker={@filters.worker}
                phx-value-search={@filters.search}
                class={[
                  "inline-flex min-w-0 items-center justify-center gap-2 whitespace-nowrap rounded-sm px-3 py-2 text-sm font-medium transition-all",
                  "focus-visible:outline-none focus-visible:ring-[3px] focus-visible:ring-ring/50",
                  @filters.state == state && "bg-background text-foreground shadow-sm"
                ]}
              >
                <span class="truncate capitalize">{state}</span>
                <.badge number variant={if(@filters.state == state, do: "default", else: "secondary")}>
                  {Map.get(@state_counts, state, 0)}
                </.badge>
              </button>
            </div>

            <div
              :if={MapSet.size(@selected_job_ids) > 0}
              class="flex flex-wrap items-center justify-between gap-3 rounded-lg border bg-muted/40 p-3"
            >
              <div class="text-sm font-medium">{MapSet.size(@selected_job_ids)} jobs selected</div>
              <div class="flex flex-wrap gap-2">
                <.button
                  :for={action <- @job_bulk_actions}
                  size="sm"
                  variant={bulk_variant(action)}
                  phx-click={JS.push("bulk_job_action", value: %{action: action})}
                >
                  {job_action_label(action)}
                </.button>
                <.button size="sm" variant="ghost" phx-click="clear_job_selection">Clear</.button>
              </div>
            </div>

            <.table_container>
              <.table aria-label="Background jobs">
                <.table_header>
                  <.table_row>
                    <.table_head class="w-10">
                      <.button variant="ghost" size="icon" phx-click="select_page_jobs" aria-label="Select page jobs">
                        <.icon name="select_all" size="sm" />
                      </.button>
                    </.table_head>
                    <.table_head>State</.table_head>
                    <.table_head>Queue</.table_head>
                    <.table_head>Worker</.table_head>
                    <.table_head>Attempts</.table_head>
                    <.table_head>Scheduled</.table_head>
                  </.table_row>
                </.table_header>
                <.table_body>
                  <.table_row
                    :for={job <- @jobs}
                    class="cursor-pointer"
                    phx-click={JS.push("open_job_details", value: %{job_id: job.id})}
                  >
                    <.table_cell>
                      <input
                        type="checkbox"
                        checked={selected_job?(@selected_job_ids, job.id)}
                        phx-click="toggle_job_select"
                        phx-value-job_id={job.id}
                        class="size-4 rounded border-input"
                      />
                    </.table_cell>
                    <.table_cell><.state_badge state={job.state} /></.table_cell>
                    <.table_cell>{job.queue}</.table_cell>
                    <.table_cell class="max-w-72 truncate">{worker_name(job.worker)}</.table_cell>
                    <.table_cell>{job.attempt}/{job.max_attempts}</.table_cell>
                    <.table_cell>{format_datetime(job.scheduled_at)}</.table_cell>
                  </.table_row>
                  <.table_empty>
                    <div class="py-8 text-center text-muted-foreground">No jobs found</div>
                  </.table_empty>
                </.table_body>
              </.table>
            </.table_container>

            <.pagination
              id="oban-webui-jobs-pagination"
              page={@filters.page}
              total_pages={@total_pages}
              page_size={@filters.page_size}
              total_entries={@total_jobs}
              on_change="paginate"
            />
        </div>

        <div :if={@active_tab == "queues"} class="space-y-3">
            <div
              :if={MapSet.size(@selected_queue_names) > 0}
              class="flex flex-wrap items-center justify-between gap-3 rounded-lg border bg-muted/40 p-3"
            >
              <div class="text-sm font-medium">{MapSet.size(@selected_queue_names)} queues selected</div>
              <div class="flex flex-wrap gap-2">
                <.button
                  :for={action <- @queue_actions}
                  size="sm"
                  variant="outline"
                  phx-click={JS.push("bulk_queue_action", value: %{action: action})}
                >
                  {String.capitalize(action)}
                </.button>
                <.button size="sm" variant="ghost" phx-click="clear_queue_selection">Clear</.button>
              </div>
            </div>

            <.table_container>
              <.table aria-label="Background job queues">
                <.table_header>
                  <.table_row>
                    <.table_head class="w-10">
                      <.button variant="ghost" size="icon" phx-click="select_all_queues" aria-label="Select queues">
                        <.icon name="select_all" size="sm" />
                      </.button>
                    </.table_head>
                    <.table_head>Queue</.table_head>
                    <.table_head>Status</.table_head>
                    <.table_head>Pending</.table_head>
                    <.table_head>Running</.table_head>
                    <.table_head class="text-right">Operations</.table_head>
                  </.table_row>
                </.table_header>
                <.table_body>
                  <.table_row :for={queue <- @queues}>
                    <.table_cell>
                      <input
                        type="checkbox"
                        checked={selected_queue?(@selected_queue_names, queue.name)}
                        disabled={!queue.manageable?}
                        phx-click="toggle_queue_select"
                        phx-value-queue={queue.name}
                        class="size-4 rounded border-input disabled:opacity-40"
                      />
                    </.table_cell>
                    <.table_cell class="font-medium">{queue.name}</.table_cell>
                    <.table_cell>
                      <.badge variant={queue_status_variant(queue.status)}>
                        {queue_status_label(queue.status)}
                      </.badge>
                    </.table_cell>
                    <.table_cell>{queue.pending}</.table_cell>
                    <.table_cell>{queue.running}</.table_cell>
                    <.table_cell class="text-right">
                      <.button
                        :if={queue.next_action}
                        variant="outline"
                        size="sm"
                        phx-click={JS.push("queue_action", value: %{queue: queue.name, action: queue.next_action})}
                      >
                        {String.capitalize(queue.next_action)}
                      </.button>
                      <span :if={!queue.next_action} class="text-sm text-muted-foreground">-</span>
                    </.table_cell>
                  </.table_row>
                  <.table_empty>
                    <div class="py-8 text-center text-muted-foreground">No queues found</div>
                  </.table_empty>
                </.table_body>
              </.table>
            </.table_container>
        </div>
      </.page_content>

      <.sheet id="oban-webui-job-details" on-close={JS.push("close_job_details")}>
        <.sheet_content
          side="right"
          size="lg"
          style="width: 42vw; max-width: calc(100vw - 2rem); min-width: min(720px, calc(100vw - 2rem));"
        >
          <.sheet_header class="gap-4">
            <div class="flex items-start justify-between gap-4" style="padding-right: 4rem;">
              <div>
                <.sheet_title>Job details</.sheet_title>
                <.sheet_description :if={@selected_job}>
                  #{@selected_job.id} · {@selected_job.worker}
                </.sheet_description>
              </div>
              <div :if={@selected_job} class="flex flex-wrap justify-end gap-2">
                <.button
                  :for={action <- Jobs.available_job_actions(@selected_job)}
                  size="sm"
                  variant={bulk_variant(action)}
                  phx-click={JS.push("job_action", value: %{job_id: @selected_job.id, action: action})}
                >
                  {job_action_label(action)}
                </.button>
              </div>
            </div>
          </.sheet_header>

          <div :if={@selected_job} class="mt-6 space-y-5 overflow-auto">
            <div class="grid gap-3 md:grid-cols-3">
              <.detail label="State" value={@selected_job.state} />
              <.detail label="Queue" value={@selected_job.queue} />
              <.detail label="Attempt" value={"#{@selected_job.attempt}/#{@selected_job.max_attempts}"} />
              <.detail label="Inserted" value={format_datetime(@selected_job.inserted_at)} />
              <.detail label="Scheduled" value={format_datetime(@selected_job.scheduled_at)} />
              <.detail label="Completed" value={format_datetime(@selected_job.completed_at)} />
            </div>

            <.code_block title="Arguments" value={pretty_term(@selected_job.args)} />
            <.code_block title="Meta" value={pretty_term(@selected_job.meta)} />
            <.code_block title="Errors" value={pretty_term(@selected_job.errors)} />
          </div>

          <.sheet_footer>
            <.button variant="outline" phx-click="close_job_details">Close</.button>
          </.sheet_footer>
        </.sheet_content>
      </.sheet>
    </.page>
    """
  end

  attr(:state, :string, required: true)

  defp state_badge(assigns) do
    ~H"""
    <.badge variant={state_variant(@state)} class="capitalize">{@state}</.badge>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)

  defp detail(assigns) do
    ~H"""
    <div class="rounded-lg border p-3">
      <div class="text-xs font-medium uppercase text-muted-foreground">{@label}</div>
      <div class="mt-1 break-words text-sm font-medium">{@value}</div>
    </div>
    """
  end

  attr(:title, :string, required: true)
  attr(:value, :string, required: true)

  defp code_block(assigns) do
    ~H"""
    <section>
      <h3 class="mb-2 text-sm font-semibold">{@title}</h3>
      <pre class="max-h-80 overflow-auto rounded-lg border bg-muted/50 p-3 text-xs leading-relaxed"><code>{@value}</code></pre>
    </section>
    """
  end

  defp refresh(socket) do
    params =
      socket.assigns.filters
      |> Filters.to_params()
      |> Map.put("tab", socket.assigns.active_tab)

    push_patch(socket, to: build_path(socket.assigns.current_path, params))
  end

  defp build_path(path, params) do
    query =
      params
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> URI.encode_query()

    if query == "", do: path, else: "#{path}?#{query}"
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
  end

  defp apply_bulk_job_action(_oban_name, nil, _job_id, _action, {ok, skipped, missing, fail}) do
    {ok, skipped, missing + 1, fail}
  end

  defp apply_bulk_job_action(oban_name, job, job_id, action, {ok, skipped, missing, fail}) do
    if Jobs.job_action_allowed?(job, action) do
      case Jobs.perform_job_action(oban_name, job_id, action) do
        :ok -> {ok + 1, skipped, missing, fail}
        _ -> {ok, skipped, missing, fail + 1}
      end
    else
      {ok, skipped + 1, missing, fail}
    end
  end

  defp filter_form(filters) do
    %{
      "search" => filters.search,
      "state" => filters.state,
      "queue" => filters.queue,
      "worker" => filters.worker
    }
  end

  defp parse_job_id(raw_job_id) do
    case parse_positive_integer(raw_job_id, 0) do
      0 -> {:error, :invalid_job_id}
      job_id -> {:ok, job_id}
    end
  end

  defp selected_job?(selected_ids, job_id), do: MapSet.member?(selected_ids, job_id)
  defp selected_queue?(selected_names, queue_name), do: MapSet.member?(selected_names, queue_name)

  defp parse_tab("queues"), do: "queues"
  defp parse_tab(_), do: "jobs"

  defp top_tab_class(active_tab, tab) do
    [
      "inline-flex items-center justify-center whitespace-nowrap rounded-sm px-3 py-1.5 text-sm font-medium transition-all",
      "focus-visible:outline-none focus-visible:ring-[3px] focus-visible:ring-ring/50",
      active_tab == tab && "bg-background text-foreground shadow-sm"
    ]
  end

  defp inline_input_class(extra \\ nil) do
    [
      "h-9 rounded-md border border-input bg-background px-3 text-sm shadow-sm",
      "focus-visible:outline-none focus-visible:ring-[3px] focus-visible:ring-ring/50",
      extra || "min-w-36"
    ]
  end

  defp state_variant("available"), do: "secondary"
  defp state_variant("scheduled"), do: "outline"
  defp state_variant("executing"), do: "default"
  defp state_variant("retryable"), do: "secondary"
  defp state_variant("completed"), do: "success"
  defp state_variant("cancelled"), do: "outline"
  defp state_variant("discarded"), do: "destructive"
  defp state_variant(_), do: "outline"

  defp queue_status_variant("running"), do: "success"
  defp queue_status_variant("paused"), do: "destructive"
  defp queue_status_variant("external"), do: "secondary"
  defp queue_status_variant(_), do: "outline"

  defp queue_status_label("running"), do: "running"
  defp queue_status_label("paused"), do: "paused"
  defp queue_status_label("inactive"), do: "inactive"
  defp queue_status_label("external"), do: "external"
  defp queue_status_label(_), do: "unknown"

  defp bulk_variant("delete"), do: "destructive"
  defp bulk_variant(_), do: "outline"

  defp job_action_label("retry"), do: "Retry"
  defp job_action_label("cancel"), do: "Cancel"
  defp job_action_label("delete"), do: "Delete"
  defp job_action_label(action), do: String.capitalize(action)

  defp worker_name(nil), do: "-"

  defp worker_name(worker) do
    worker
    |> to_string()
    |> String.split(".")
    |> List.last()
  end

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
