# Seite „Meine Aufgaben“: offene Vorgänge, auf die das angemeldete Konto
# reagieren soll, je Art mit Anzahl und Alter. Rein lesend.
class UserTasksController < ApplicationController
  before_action :authenticate_user

  # GET /api/v2/user/tasks
  def index
    render json: { tasks: UserTasks.new(current_user).call }
  end
end
