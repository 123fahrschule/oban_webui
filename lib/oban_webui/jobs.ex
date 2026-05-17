defmodule ObanWebUI.Jobs do
  @moduledoc false

  import Ecto.Query

  alias Oban.Job

  @active_states ~w(available scheduled executing retryable)
  @job_action_matrix %{
    "available" => ~w(cancel delete),
    "scheduled" => ~w(cancel delete),
    "executing" => ~w(cancel),
    "retryable" => ~w(retry cancel delete),
    "completed" => ~w(retry delete),
    "cancelled" => ~w(retry delete),
    "discarded" => ~w(retry delete)
  }

  def fetch_dashboard(oban_name, filters) do
    %{jobs: jobs, total: total, total_pages: total_pages} = list_jobs(oban_name, filters)

    %{
      jobs: jobs,
      total_jobs: total,
      total_pages: total_pages,
      state_counts: state_counts(oban_name, filters),
      queues: list_queues(oban_name),
      workers: list_workers(oban_name)
    }
  end

  def list_jobs(oban_name, filters) do
    query =
      Job
      |> apply_state_filter(filters.state)
      |> apply_queue_filter(filters.queue)
      |> apply_worker_filter(filters.worker)
      |> apply_search_filter(filters.search)

    repo = repo_for(oban_name)
    total = repo.aggregate(query, :count, :id)

    row_offset = page_offset(filters.page, filters.page_size)

    jobs =
      query
      |> order_by([job], desc: job.id)
      |> limit(^filters.page_size)
      |> offset(^row_offset)
      |> repo.all()

    %{
      jobs: jobs,
      total: total,
      total_pages: total_pages(total, filters.page_size)
    }
  end

  def get_job(oban_name, job_id) when is_integer(job_id) and job_id > 0 do
    repo = repo_for(oban_name)
    repo.get(Job, job_id)
  end

  def get_job(_oban_name, _job_id), do: nil

  def get_jobs(oban_name, job_ids) when is_list(job_ids) do
    normalized_ids =
      job_ids
      |> Enum.filter(&(is_integer(&1) and &1 > 0))
      |> Enum.uniq()

    if normalized_ids == [] do
      []
    else
      repo = repo_for(oban_name)

      from(job in Job, where: job.id in ^normalized_ids)
      |> repo.all()
    end
  end

  def get_jobs(_oban_name, _job_ids), do: []

  def state_counts(oban_name) do
    state_counts(oban_name, %{queue: nil, worker: nil, search: nil})
  end

  def state_counts(oban_name, filters) do
    repo = repo_for(oban_name)

    counts =
      Job
      |> apply_queue_filter(filters.queue)
      |> apply_worker_filter(filters.worker)
      |> apply_search_filter(filters.search)
      |> group_by([job], job.state)
      |> select([job], {job.state, count(job.id)})
      |> repo.all()
      |> Map.new()

    total = counts |> Map.values() |> Enum.sum()

    counts
    |> Map.put_new("available", 0)
    |> Map.put_new("scheduled", 0)
    |> Map.put_new("executing", 0)
    |> Map.put_new("retryable", 0)
    |> Map.put_new("completed", 0)
    |> Map.put_new("cancelled", 0)
    |> Map.put_new("discarded", 0)
    |> Map.put("all", total)
  end

  def list_queues(oban_name) do
    repo = repo_for(oban_name)

    configured_queue_map =
      oban_name
      |> configured_queues()
      |> Map.new(fn queue_atom ->
        {Atom.to_string(queue_atom), queue_atom}
      end)

    known_queue_names = Map.keys(configured_queue_map)

    queue_names =
      from(job in Job, distinct: job.queue, select: job.queue)
      |> repo.all()
      |> Enum.concat(known_queue_names)
      |> Enum.uniq()
      |> Enum.sort()

    pending_counts =
      from(job in Job,
        where: job.state in ^@active_states,
        group_by: job.queue,
        select: {job.queue, count(job.id)}
      )
      |> repo.all()
      |> Map.new()

    running_counts =
      from(job in Job,
        where: job.state == "executing",
        group_by: job.queue,
        select: {job.queue, count(job.id)}
      )
      |> repo.all()
      |> Map.new()

    Enum.map(queue_names, fn queue ->
      queue_atom = Map.get(configured_queue_map, queue)
      manageable? = not is_nil(queue_atom)
      {status, next_action} = queue_runtime_status(oban_name, queue_atom)

      %{
        name: queue,
        pending: Map.get(pending_counts, queue, 0),
        running: Map.get(running_counts, queue, 0),
        manageable?: manageable?,
        status: status,
        next_action: next_action
      }
    end)
  end

  def list_workers(oban_name) do
    repo = repo_for(oban_name)

    from(job in Job,
      where: not is_nil(job.worker),
      distinct: job.worker,
      order_by: [asc: job.worker],
      select: job.worker,
      limit: 300
    )
    |> repo.all()
  end

  def perform_job_action(oban_name, job_id, "retry"),
    do: normalize_result(Oban.retry_job(oban_name, job_id))

  def perform_job_action(oban_name, job_id, "cancel"),
    do: normalize_result(Oban.cancel_job(oban_name, job_id))

  def perform_job_action(oban_name, job_id, "delete"),
    do: normalize_result(Oban.delete_job(oban_name, job_id))

  def perform_job_action(oban_name, job_id, "discard"),
    do: perform_job_action(oban_name, job_id, "delete")

  def perform_job_action(_oban_name, _job_id, _action), do: {:error, :unsupported_action}

  def perform_queue_action(oban_name, queue_name, "pause") do
    with {:ok, queue_atom} <- queue_atom(oban_name, queue_name) do
      Oban.pause_queue(oban_name, queue: queue_atom)
      |> normalize_result()
    end
  end

  def perform_queue_action(oban_name, queue_name, "resume") do
    with {:ok, queue_atom} <- queue_atom(oban_name, queue_name) do
      Oban.resume_queue(oban_name, queue: queue_atom)
      |> normalize_result()
    end
  end

  def perform_queue_action(_oban_name, _queue_name, _action), do: {:error, :unsupported_action}

  def perform_all_queues_action(oban_name, "pause"),
    do: normalize_result(Oban.pause_all_queues(oban_name))

  def perform_all_queues_action(oban_name, "resume"),
    do: normalize_result(Oban.resume_all_queues(oban_name))

  def perform_all_queues_action(_oban_name, _action), do: {:error, :unsupported_action}

  def available_job_actions(%Job{state: state}), do: available_job_actions(state)

  def available_job_actions(state) when is_binary(state),
    do: Map.get(@job_action_matrix, state, ~w(delete))

  def available_job_actions(_), do: ~w(delete)

  def job_action_allowed?(job_or_state, action) when is_binary(action),
    do: action in available_job_actions(job_or_state)

  def job_action_allowed?(_job_or_state, _action), do: false

  defp queue_runtime_status(_oban_name, nil), do: {"external", nil}

  defp queue_runtime_status(oban_name, queue_atom) when is_atom(queue_atom) do
    case Oban.check_queue(oban_name, queue: queue_atom) do
      %{paused: true} -> {"paused", "resume"}
      %{paused: false} -> {"running", "pause"}
      _ -> {"inactive", nil}
    end
  rescue
    _ -> {"inactive", nil}
  end

  defp queue_atom(oban_name, queue_name) when is_binary(queue_name) do
    queue_atom =
      oban_name
      |> configured_queues()
      |> Enum.find(&(Atom.to_string(&1) == queue_name))

    if queue_atom do
      {:ok, queue_atom}
    else
      {:error, :queue_not_configured}
    end
  end

  defp queue_atom(_oban_name, _queue_name), do: {:error, :invalid_queue}

  defp configured_queues(oban_name) do
    oban_name
    |> Oban.config()
    |> Map.get(:queues, [])
    |> case do
      queues when is_list(queues) -> Keyword.keys(queues)
      queues when is_map(queues) -> Map.keys(queues)
      _ -> []
    end
  end

  defp apply_state_filter(query, "all"), do: query
  defp apply_state_filter(query, nil), do: query
  defp apply_state_filter(query, state), do: where(query, [job], job.state == ^state)

  defp apply_queue_filter(query, nil), do: query
  defp apply_queue_filter(query, queue), do: where(query, [job], job.queue == ^queue)

  defp apply_worker_filter(query, nil), do: query

  defp apply_worker_filter(query, worker) do
    pattern = "%#{worker}%"
    where(query, [job], ilike(job.worker, ^pattern))
  end

  defp apply_search_filter(query, nil), do: query

  defp apply_search_filter(query, search) do
    pattern = "%#{search}%"

    where(
      query,
      [job],
      ilike(job.worker, ^pattern) or
        ilike(job.queue, ^pattern) or
        fragment("CAST(? AS text) ILIKE ?", job.args, ^pattern)
    )
  end

  defp repo_for(oban_name) do
    oban_name
    |> Oban.config()
    |> Map.fetch!(:repo)
  end

  defp page_offset(page, page_size), do: max(page - 1, 0) * page_size

  defp total_pages(0, _page_size), do: 1

  defp total_pages(total, page_size) do
    total
    |> Kernel./(page_size)
    |> Float.ceil()
    |> trunc()
  end

  defp normalize_result(:ok), do: :ok
  defp normalize_result({:ok, _}), do: :ok
  defp normalize_result(other), do: other
end
